package connector

import (
	"context"
	"fmt"
	"net/url"
	"strings"
	"time"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/format"
	"maunium.net/go/mautrix/id"

	"rocketchat-bridge/pkg/emoji"
	"rocketchat-bridge/pkg/rocketchat"
)

var (
	_ bridgev2.EditHandlingNetworkAPI        = (*RocketClient)(nil)
	_ bridgev2.ReactionHandlingNetworkAPI    = (*RocketClient)(nil)
	_ bridgev2.RedactionHandlingNetworkAPI   = (*RocketClient)(nil)
	_ bridgev2.ReadReceiptHandlingNetworkAPI = (*RocketClient)(nil)
	_ bridgev2.TypingHandlingNetworkAPI      = (*RocketClient)(nil)
)

// toRocketText converts a Matrix message body to Rocket.Chat markdown.
func (c *RocketClient) toRocketText(ctx context.Context, content *event.MessageEventContent) string {
	text := content.Body
	if content.Format == event.FormatHTML {
		parser := &format.HTMLParser{
			TabsToSpaces:   4,
			Newline:        "\n",
			HorizontalLine: "\n---\n",
			BoldConverter:  func(s string, _ format.Context) string { return "*" + s + "*" },
			ItalicConverter: func(s string, _ format.Context) string {
				return "_" + s + "_"
			},
			StrikethroughConverter:  func(s string, _ format.Context) string { return "~" + s + "~" },
			MonospaceConverter:      func(s string, _ format.Context) string { return "`" + s + "`" },
			MonospaceBlockConverter: format.DefaultMonospaceBlockConverter,
			SpoilerConverter: func(s, _ string, _ format.Context) string {
				return "||" + s + "||"
			},
			LinkConverter: func(text, href string, _ format.Context) string {
				if text == href {
					return href
				}
				return fmt.Sprintf("[%s](%s)", text, href)
			},
			PillConverter: func(displayname, mxid, eventID string, fctx format.Context) string {
				if username := c.usernameForMXID(fctx.Ctx, id.UserID(mxid)); username != "" {
					return "@" + username
				}
				return format.DefaultPillConverter(displayname, mxid, eventID, fctx)
			},
		}
		text = parser.Parse(content.FormattedBody, format.NewContext(ctx))
	}
	if content.MsgType == event.MsgEmote {
		text = "_" + text + "_"
	}
	return text
}

// usernameForMXID finds the Rocket.Chat username behind a pill.
func (c *RocketClient) usernameForMXID(ctx context.Context, mxid id.UserID) string {
	if mxid == c.UserLogin.UserMXID {
		return c.myUsername()
	}
	userID, ok := c.Main.Bridge.Matrix.ParseGhostMXID(mxid)
	if !ok {
		return ""
	}
	ghost, err := c.Main.Bridge.GetExistingGhostByID(ctx, userID)
	if err != nil || ghost == nil {
		return ""
	}
	return ghost.Metadata.(*GhostMetadata).Username
}

// messageLink is the permalink Rocket.Chat recognizes to quote a message.
func (c *RocketClient) messageLink(portal *bridgev2.Portal, messageID networkid.MessageID) string {
	meta := portal.Metadata.(*PortalMetadata)
	var path string
	switch meta.Type {
	case rocketchat.RoomTypeChannel:
		path = "channel/" + url.PathEscape(meta.Name)
	case rocketchat.RoomTypePrivate:
		path = "group/" + url.PathEscape(meta.Name)
	default:
		path = "direct/" + url.PathEscape(string(portal.ID))
	}
	link, _ := c.API.URL(path)
	link.RawQuery = url.Values{"msg": {string(messageID)}}.Encode()
	return link.String()
}

func threadID(msg *bridgev2.MatrixMessage) string {
	if msg.ThreadRoot == nil {
		return ""
	}
	if msg.ThreadRoot.ThreadRoot != "" {
		return string(msg.ThreadRoot.ThreadRoot)
	}
	return string(msg.ThreadRoot.ID)
}

func (c *RocketClient) HandleMatrixMessage(ctx context.Context, msg *bridgev2.MatrixMessage) (*bridgev2.MatrixMessageResponse, error) {
	content := msg.Content
	tmid := threadID(msg)
	var text string
	if content.MsgType.IsMedia() {
		if content.FileName != "" && content.FileName != content.Body {
			text = c.toRocketText(ctx, content)
		}
	} else {
		text = c.toRocketText(ctx, content)
	}
	if msg.ReplyTo != nil && tmid == "" {
		text = fmt.Sprintf("[ ](%s) %s", c.messageLink(msg.Portal, msg.ReplyTo.ID), text)
	}

	var sent *rocketchat.Message
	var txn networkid.TransactionID
	roomID := string(msg.Portal.ID)
	if content.MsgType.IsMedia() || msg.Event.Type == event.EventSticker {
		data, err := c.Main.Bridge.Bot.DownloadMedia(ctx, content.URL, content.File)
		if err != nil {
			return nil, fmt.Errorf("%w: %w", bridgev2.ErrMediaDownloadFailed, err)
		}
		fileName := content.FileName
		if fileName == "" {
			fileName = content.Body
		}
		mimeType := "application/octet-stream"
		if content.Info != nil && content.Info.MimeType != "" {
			mimeType = content.Info.MimeType
		}
		fileID, err := c.API.UploadFile(ctx, roomID, fileName, mimeType, data)
		if err != nil {
			return nil, err
		}
		txn = networkid.TransactionID("file:" + fileID)
		msg.AddPendingToIgnore(txn)
		sent, err = c.API.SendFile(ctx, roomID, fileID, text, tmid)
		if err != nil {
			msg.RemovePending(txn)
			return nil, err
		}
	} else {
		messageID := rocketchat.NewMessageID()
		txn = networkid.TransactionID(messageID)
		msg.AddPendingToIgnore(txn)
		var err error
		sent, err = c.API.SendMessage(ctx, &rocketchat.OutgoingMessage{
			ID:       messageID,
			RoomID:   roomID,
			Msg:      text,
			ThreadID: tmid,
		})
		if err != nil {
			msg.RemovePending(txn)
			return nil, err
		}
	}
	ts := sent.TS.Time
	if ts.IsZero() {
		ts = time.Now()
	}
	return &bridgev2.MatrixMessageResponse{
		DB: &database.Message{
			ID:        networkid.MessageID(sent.ID),
			SenderID:  networkid.UserID(c.myID()),
			Timestamp: ts,
			Metadata:  &MessageMetadata{},
		},
		StreamOrder:   ts.UnixMilli(),
		RemovePending: txn,
	}, nil
}

func (c *RocketClient) HandleMatrixEdit(ctx context.Context, msg *bridgev2.MatrixEdit) error {
	text := c.toRocketText(ctx, msg.Content)
	// chat.update replaces the whole text, keep the quote of a reply
	original, err := c.API.GetMessage(ctx, string(msg.EditTarget.ID))
	if err != nil {
		return err
	}
	if loc := quoteLinkRegex.FindStringIndex(original.Msg); loc != nil && loc[0] == 0 {
		text = original.Msg[:loc[1]] + text
	}
	edited, err := c.API.UpdateMessage(ctx, string(msg.Portal.ID), string(msg.EditTarget.ID), text)
	if err != nil {
		return err
	}
	if edited.EditedAt != nil {
		msg.EditTarget.Metadata.(*MessageMetadata).EditedAt = edited.EditedAt.UnixMilli()
	}
	return nil
}

func (c *RocketClient) HandleMatrixMessageRemove(ctx context.Context, msg *bridgev2.MatrixMessageRemove) error {
	return c.API.DeleteMessage(ctx, string(msg.Portal.ID), string(msg.TargetMessage.ID))
}

func (c *RocketClient) PreHandleMatrixReaction(ctx context.Context, msg *bridgev2.MatrixReaction) (bridgev2.MatrixReactionPreResponse, error) {
	key := msg.Content.RelatesTo.Key
	shortcode := emoji.Shortcode(key)
	if shortcode == "" {
		// custom emoji reactions come back as `:name:`
		if name := strings.Trim(key, ":"); len(key) > 2 && key == ":"+name+":" {
			shortcode = name
		} else {
			return bridgev2.MatrixReactionPreResponse{}, fmt.Errorf("%w: %s isn't an emoji Rocket.Chat knows", bridgev2.ErrUnsupportedMessageType, key)
		}
	}
	return bridgev2.MatrixReactionPreResponse{
		SenderID: networkid.UserID(c.myID()),
		EmojiID:  networkid.EmojiID(":" + shortcode + ":"),
		Emoji:    key,
	}, nil
}

func (c *RocketClient) HandleMatrixReaction(ctx context.Context, msg *bridgev2.MatrixReaction) (*database.Reaction, error) {
	return &database.Reaction{}, c.API.React(ctx, string(msg.TargetMessage.ID), string(msg.PreHandleResp.EmojiID), true)
}

func (c *RocketClient) HandleMatrixReactionRemove(ctx context.Context, msg *bridgev2.MatrixReactionRemove) error {
	return c.API.React(ctx, string(msg.TargetReaction.MessageID), string(msg.TargetReaction.EmojiID), false)
}

func (c *RocketClient) HandleMatrixReadReceipt(ctx context.Context, msg *bridgev2.MatrixReadReceipt) error {
	return c.API.MarkRead(ctx, string(msg.Portal.ID))
}

func (c *RocketClient) HandleMatrixTyping(ctx context.Context, msg *bridgev2.MatrixTyping) error {
	rt := c.rt.Load()
	if rt == nil {
		return nil
	}
	activities := []string{}
	if msg.IsTyping {
		activities = append(activities, "user-typing")
	}
	_, err := rt.Call(ctx, "stream-notify-room", string(msg.Portal.ID)+"/user-activity", c.myUsername(), activities, map[string]any{})
	return err
}
