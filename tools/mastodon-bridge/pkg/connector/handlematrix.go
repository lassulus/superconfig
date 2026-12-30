package connector

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"mastodon-bridge/pkg/api"
)

var (
	_ bridgev2.EditHandlingNetworkAPI      = (*MastodonClient)(nil)
	_ bridgev2.ReactionHandlingNetworkAPI  = (*MastodonClient)(nil)
	_ bridgev2.RedactionHandlingNetworkAPI = (*MastodonClient)(nil)
)

// refuse is an error shown in the room: nothing was posted.
func refuse(format string, args ...any) error {
	return bridgev2.WrapErrorInStatus(fmt.Errorf(format, args...)).
		WithIsCertain(true).WithErrorAsMessage().WithSendNotice(true).
		WithStatus(event.MessageStatusFail).WithErrorReason(event.MessageStatusUnsupported)
}

func (c *MastodonClient) defaultVis() string {
	v, _ := c.defaultVisibility.Load().(string)
	return v
}

// mastodonText converts what the user wrote to the text of a post.
func (c *MastodonClient) mastodonText(ctx context.Context, content *event.MessageEventContent) string {
	return toMastodonText(content.Body, content.FormattedBody, content.Format == event.FormatHTML, func(mxid id.UserID) string {
		if mxid == c.UserLogin.UserMXID {
			return c.myHandle()
		}
		if userID, ok := c.Main.Bridge.Matrix.ParseGhostMXID(mxid); ok {
			return string(userID)
		}
		return ""
	})
}

func (c *MastodonClient) postsRoomLink(ctx context.Context) string {
	portal, err := c.Main.Bridge.GetExistingPortalByKey(ctx, c.portalKey(portalPosts))
	if err != nil || portal == nil || portal.MXID == "" {
		return "the Posts room"
	}
	return "the Posts room (" + portal.MXID.URI().MatrixToURL() + ")"
}

// recipientsCheck refuses a direct post whose text would add recipients:
// on Mastodon every @mention in a direct post can read it.
func (c *MastodonClient) recipientsCheck(text string, allowed []string) error {
	if bad := unexpectedRecipients(text, c.meta().Domain, append(allowed, c.myHandle())); len(bad) > 0 {
		return refuse("Not sent: @%s would become recipients of this direct message, but they are not in this conversation. Remove the mention.",
			strings.Join(bad, ", @"))
	}
	return nil
}

func (c *MastodonClient) lengthCheck(text, spoiler string) error {
	instance := c.instance.Load()
	if instance == nil {
		return nil
	}
	limit := instance.Configuration.Statuses.MaxCharacters
	if n := postLength(text, spoiler, instance.Configuration.Statuses.CharactersReservedPerURL); limit > 0 && n > limit {
		return refuse("Not posted: %d characters, the server allows %d.", n, limit)
	}
	return nil
}

func newTxnID() networkid.TransactionID {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return networkid.TransactionID(hex.EncodeToString(b))
}

func (c *MastodonClient) HandleMatrixMessage(ctx context.Context, msg *bridgev2.MatrixMessage) (*bridgev2.MatrixMessageResponse, error) {
	kind := portalKind(msg.Portal.ID)
	content := msg.Content
	var parent *MessageMetadata
	if msg.ReplyTo != nil {
		parent = msg.ReplyTo.Metadata.(*MessageMetadata)
		if parent.StatusID == "" {
			return nil, refuse("Not posted: that notification has no post to reply to.")
		}
	}
	isMedia := content.MsgType.IsMedia() || msg.Event.Type == event.EventSticker
	var body, description string
	if !isMedia {
		body = c.mastodonText(ctx, content)
	}
	isPostCommand := false
	if kind == kindTimeline && !isMedia && content.RelatesTo.GetReplyTo() == "" {
		// a plain message in the timeline is never published as it is, so
		// these commands work without the prefix
		switch command, text := splitCommand(body); command {
		case cmdFollow.Name, cmdUnfollow.Name:
			c.Main.Bridge.Commands.Handle(ctx, msg.Event.RoomID, msg.Event.ID, c.UserLogin.User, body, "")
			// the command answers itself, there is no message to save
			return &bridgev2.MatrixMessageResponse{Pending: true}, nil
		case cmdPost.Name:
			if text == "" {
				return nil, refuse("Not posted: write the text after \"post\".")
			}
			body, isPostCommand = text, true
		}
	}
	if parent == nil && !isPostCommand && (kind == kindTimeline || kind == kindNotifications) {
		return nil, refuse("Not posted: messages here are only published as replies to a post. Write new posts in %s or as \"post <text>\" in the timeline.", c.postsRoomLink(ctx))
	}

	toot := &mastodon.Toot{}
	var prefixHandles, allowed []string
	switch {
	case kind == kindDM:
		prefixHandles = dmParticipants(msg.Portal.ID)
		allowed = prefixHandles
		toot.Visibility = mastodon.VisibilityDirectMessage
		if parent == nil {
			last, err := c.Main.Bridge.DB.Message.GetLastPartAtOrBeforeTime(ctx, msg.Portal.PortalKey, time.UnixMilli(msg.Event.Timestamp))
			if err != nil {
				return nil, err
			} else if last != nil {
				parent = last.Metadata.(*MessageMetadata)
			}
		}
	case parent != nil:
		prefixHandles = append([]string{parent.Author}, parent.Mentions...)
		allowed = prefixHandles
		toot.Visibility = replyVisibility(c.defaultVis(), parent.Visibility)
	}
	if parent != nil {
		toot.InReplyToID = mastodon.ID(parent.StatusID)
	}
	slices.Sort(prefixHandles)
	prefixHandles = slices.DeleteFunc(slices.Compact(prefixHandles), func(h string) bool { return h == "" || h == c.myHandle() })
	prefix := mentionPrefix(prefixHandles)

	// a caption is the alt text
	if isMedia && content.FileName != "" && content.Body != content.FileName {
		description = content.Body
	}
	toot.Status = strings.TrimSpace(prefix + body)
	if toot.Visibility == mastodon.VisibilityDirectMessage {
		if err := c.recipientsCheck(body, allowed); err != nil {
			return nil, err
		}
	}
	if err := c.lengthCheck(toot.Status, ""); err != nil {
		return nil, err
	}

	partID := networkid.PartID("")
	if isMedia {
		data, err := c.Main.Bridge.Bot.DownloadMedia(ctx, content.URL, content.File)
		if err != nil {
			return nil, fmt.Errorf("%w: %w", bridgev2.ErrMediaDownloadFailed, err)
		}
		fileName := cmpOr(content.FileName, content.Body)
		mimeType := "application/octet-stream"
		if content.Info != nil && content.Info.MimeType != "" {
			mimeType = content.Info.MimeType
		}
		mediaID, err := c.API.UploadMedia(ctx, data, fileName, mimeType, description)
		if err != nil {
			return nil, err
		}
		toot.MediaIDs = []mastodon.ID{mediaID}
		partID = networkid.PartID("m" + mediaID)
	}

	txn := newTxnID()
	msg.AddPendingToIgnore(txn)
	c.postMu.Lock()
	st, err := c.API.PostStatus(api.WithIdempotencyKey(ctx, string(txn)), toot)
	if err == nil {
		c.sent[st.ID] = sentStatus{portal: msg.Portal.PortalKey, txn: txn}
	}
	c.postMu.Unlock()
	if err != nil {
		msg.RemovePending(txn)
		return nil, err
	}
	meta := c.statusMeta(&api.Status{Status: *st})
	meta.Prefix = prefix
	meta.PostCommand = isPostCommand
	return &bridgev2.MatrixMessageResponse{
		DB: &database.Message{
			ID:        messageID(kind, st.ID),
			PartID:    partID,
			SenderID:  networkid.UserID(c.myHandle()),
			Timestamp: st.CreatedAt,
			Metadata:  meta,
		},
		StreamOrder:   st.CreatedAt.UnixMilli(),
		RemovePending: txn,
	}, nil
}

func (c *MastodonClient) HandleMatrixEdit(ctx context.Context, msg *bridgev2.MatrixEdit) error {
	meta := msg.EditTarget.Metadata.(*MessageMetadata)
	switch {
	case meta.StatusID == "" || meta.Author != c.myHandle():
		return refuse("Not edited: only your own posts can be edited.")
	case msg.EditTarget.PartID != "":
		return refuse("Not edited: only the text of a post can be edited.")
	case meta.HasPoll:
		return refuse("Not edited: editing a post with a poll through the bridge would remove the poll.")
	}
	current, err := c.API.Status(ctx, mastodon.ID(meta.StatusID))
	if err != nil {
		return err
	}
	body := c.mastodonText(ctx, msg.Content)
	if command, text := splitCommand(body); meta.PostCommand && command == cmdPost.Name {
		body = text
	}
	if current.Visibility == mastodon.VisibilityDirectMessage {
		allowed := dmParticipants(msg.Portal.ID)
		for _, m := range current.Mentions {
			allowed = append(allowed, handle(m.Acct, c.meta().Domain))
		}
		if err = c.recipientsCheck(body, allowed); err != nil {
			return err
		}
	}
	toot := &mastodon.Toot{
		Status:      strings.TrimSpace(meta.Prefix + body),
		Sensitive:   current.Sensitive,
		SpoilerText: current.SpoilerText,
		Language:    current.Language,
	}
	if err = c.lengthCheck(toot.Status, toot.SpoilerText); err != nil {
		return err
	}
	for _, att := range current.MediaAttachments {
		toot.MediaIDs = append(toot.MediaIDs, att.ID)
	}
	edited, err := c.API.UpdateStatus(ctx, toot, mastodon.ID(meta.StatusID))
	if err != nil {
		return err
	}
	// the stream sends the edit back, it is already shown
	meta.EditedAt = edited.EditedAt
	return nil
}

func (c *MastodonClient) HandleMatrixMessageRemove(ctx context.Context, msg *bridgev2.MatrixMessageRemove) error {
	meta := msg.TargetMessage.Metadata.(*MessageMetadata)
	if meta.StatusID == "" || meta.Author != c.myHandle() {
		return refuse("Not deleted: only your own posts can be deleted.")
	}
	return c.API.DeleteStatus(ctx, mastodon.ID(meta.StatusID))
}

func (c *MastodonClient) PreHandleMatrixReaction(ctx context.Context, msg *bridgev2.MatrixReaction) (bridgev2.MatrixReactionPreResponse, error) {
	resp := bridgev2.MatrixReactionPreResponse{SenderID: networkid.UserID(c.myHandle())}
	switch strings.TrimSuffix(msg.Content.RelatesTo.Key, "\ufe0f") {
	case emojiFavourite:
		resp.EmojiID, resp.Emoji = emojiIDFav, emojiFavourite
	case emojiReblog:
		resp.EmojiID, resp.Emoji = emojiIDReblog, emojiReblog
	case emojiFollow:
		resp.EmojiID, resp.Emoji = emojiIDFollow, emojiFollow
	default:
		return resp, refuse("Only %s (like), %s (boost) and %s (follow the author) work on Mastodon.", emojiFavourite, emojiReblog, emojiFollow)
	}
	return resp, nil
}

func (c *MastodonClient) HandleMatrixReaction(ctx context.Context, msg *bridgev2.MatrixReaction) (*database.Reaction, error) {
	meta := msg.TargetMessage.Metadata.(*MessageMetadata)
	if meta.StatusID == "" {
		return nil, refuse("This notification has no post to react to.")
	}
	var err error
	if msg.PreHandleResp.EmojiID == emojiIDFollow {
		if meta.Author == c.myHandle() {
			return nil, refuse("This is your own post, there is nobody to follow.")
		}
		if _, err = c.follow(ctx, meta.Author); err != nil {
			err = refuse("%s", c.followError(cmdFollow.Name, "@"+meta.Author, err))
		}
	} else if msg.PreHandleResp.EmojiID == emojiIDFav {
		_, err = c.API.Favourite(ctx, mastodon.ID(meta.StatusID))
	} else if meta.Visibility == mastodon.VisibilityDirectMessage ||
		(meta.Visibility == mastodon.VisibilityFollowersOnly && meta.Author != c.myHandle()) {
		return nil, refuse("This post can't be boosted: it is %s.", map[string]string{
			mastodon.VisibilityDirectMessage: "a direct message",
			mastodon.VisibilityFollowersOnly: "for followers only",
		}[meta.Visibility])
	} else {
		_, err = c.API.Reblog(ctx, mastodon.ID(meta.StatusID))
	}
	return &database.Reaction{}, err
}

func (c *MastodonClient) HandleMatrixReactionRemove(ctx context.Context, msg *bridgev2.MatrixReactionRemove) error {
	target, err := c.Main.Bridge.DB.Message.GetFirstPartByID(ctx, c.UserLogin.ID, msg.TargetReaction.MessageID)
	if err != nil {
		return err
	} else if target == nil {
		return fmt.Errorf("reacted message not found")
	}
	meta := target.Metadata.(*MessageMetadata)
	statusID := mastodon.ID(meta.StatusID)
	if msg.TargetReaction.EmojiID == emojiIDFollow {
		if _, err = c.unfollow(ctx, meta.Author); err != nil {
			err = refuse("%s", c.followError(cmdUnfollow.Name, "@"+meta.Author, err))
		}
	} else if msg.TargetReaction.EmojiID == emojiIDFav {
		_, err = c.API.Unfavourite(ctx, statusID)
	} else {
		_, err = c.API.Unreblog(ctx, statusID)
	}
	return err
}
