package connector

import (
	"context"
	"fmt"
	"html"
	"io"
	"net/http"
	"path"
	"slices"
	"strings"

	"github.com/mattn/go-mastodon"
	"github.com/rs/zerolog"
	"go.mau.fi/util/ptr"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/simplevent"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"mastodon-bridge/pkg/api"
)

const (
	emojiFavourite = "👍"
	emojiReblog    = "🔁"
	emojiFollow    = "➕"
	emojiIDFav     = networkid.EmojiID("favourite")
	emojiIDReblog  = networkid.EmojiID("reblog")
	emojiIDFollow  = networkid.EmojiID("follow")
)

// original is the status a boost boosts, else the status itself.
func original(st *api.Status) *api.Status {
	if st.Reblog != nil {
		return st.Reblog
	}
	return st
}

func inReplyTo(st *api.Status) mastodon.ID {
	if s, ok := st.InReplyToID.(string); ok {
		return mastodon.ID(s)
	}
	return ""
}

// participants are the handles of everyone a direct status is addressed to
// or from, without the user.
func (c *MastodonClient) participants(st *api.Status) []string {
	out := []string{c.handleOf(&st.Account)}
	for _, m := range st.Mentions {
		out = append(out, handle(m.Acct, c.meta().Domain))
	}
	slices.Sort(out)
	return slices.DeleteFunc(slices.Compact(out), func(h string) bool { return h == c.myHandle() })
}

// findStatusMessage looks for a status bridged in any room, under its own ID.
func (c *MastodonClient) findStatusMessage(ctx context.Context, statusID mastodon.ID, kinds ...string) *database.Message {
	if len(kinds) == 0 {
		kinds = allKinds
	}
	for _, kind := range kinds {
		part, err := c.Main.Bridge.DB.Message.GetFirstPartByID(ctx, c.UserLogin.ID, messageID(kind, statusID))
		if err != nil {
			zerolog.Ctx(ctx).Err(err).Msg("Failed to look up message")
		} else if part != nil {
			return part
		}
	}
	return nil
}

// routeStatus puts a status from the home feed (or a direct message) into
// its room.
func (c *MastodonClient) routeStatus(ctx context.Context, st *api.Status) {
	orig := original(st)
	author := c.handleOf(&st.Account)
	if author == c.myHandle() {
		// wait for a post in flight, it may be this one
		c.postMu.Lock()
		sent, ok := c.sent[orig.ID]
		delete(c.sent, orig.ID)
		c.postMu.Unlock()
		if ok {
			c.queueStatus(ctx, sent.portal.ID, st, sent.txn)
			return
		}
		if st.Reblog != nil {
			// the user's own boost is a 🔁 on the post where it is shown
			if target := c.findStatusMessage(ctx, orig.ID); target != nil {
				if sync := c.ownReactionSync(ctx, target.Room, target.ID, orig); sync != nil {
					c.UserLogin.QueueRemoteEvent(sync)
				}
				return
			}
			c.queueStatus(ctx, portalTimeline, st, "")
			return
		}
	}
	if orig.Visibility == mastodon.VisibilityDirectMessage {
		if parts := c.participants(orig); len(parts) > 0 {
			c.queueStatus(ctx, dmPortalID(parts), st, "")
		} else {
			c.queueStatus(ctx, portalPosts, st, "")
		}
		return
	}
	if author != c.myHandle() {
		c.queueStatus(ctx, portalTimeline, st, "")
		return
	}
	// the user's replies go where the parent is shown, other posts to Posts
	portal := networkid.PortalID(portalPosts)
	if parent := inReplyTo(st); parent != "" {
		if part := c.findStatusMessage(ctx, parent, kindTimeline, kindNotifications); part != nil {
			portal = part.Room.ID
		}
	}
	c.queueStatus(ctx, portal, st, "")
}

func (c *MastodonClient) queueStatus(ctx context.Context, portalID networkid.PortalID, st *api.Status, txn networkid.TransactionID) {
	msgID := messageID(portalKind(portalID), st.ID)
	orig := original(st)
	key := c.portalKey(portalID)
	c.UserLogin.QueueRemoteEvent(&simplevent.Message[*api.Status]{
		EventMeta: simplevent.EventMeta{
			Type:         bridgev2.RemoteEventMessageUpsert,
			PortalKey:    key,
			CreatePortal: true,
			Sender:       c.sender(c.handleOf(&orig.Account)),
			Timestamp:    st.CreatedAt,
			StreamOrder:  st.CreatedAt.UnixMilli(),
			LogContext: func(lc zerolog.Context) zerolog.Context {
				return lc.Str("message_id", string(msgID))
			},
		},
		Data:               st,
		ID:                 msgID,
		TransactionID:      txn,
		ConvertMessageFunc: c.convertStatus,
		HandleExistingFunc: c.handleExistingStatus,
	})
	if orig.Favourited == true || orig.Reblogged == true {
		c.UserLogin.QueueRemoteEvent(c.ownReactionSync(ctx, key, msgID, orig))
	}
}

// ownReactionSync shows the user's like and boost of a status as 👍 and 🔁.
func (c *MastodonClient) ownReactionSync(ctx context.Context, key networkid.PortalKey, msgID networkid.MessageID, st *api.Status) *simplevent.ReactionSync {
	fav, okFav := st.Favourited.(bool)
	reblog, okReblog := st.Reblogged.(bool)
	if !okFav || !okReblog {
		return nil
	}
	me := c.sender(c.myHandle())
	user := &bridgev2.ReactionSyncUser{HasAllReactions: true}
	if fav {
		user.Reactions = append(user.Reactions, &bridgev2.BackfillReaction{Sender: me, EmojiID: emojiIDFav, Emoji: emojiFavourite})
	}
	if reblog {
		user.Reactions = append(user.Reactions, &bridgev2.BackfillReaction{Sender: me, EmojiID: emojiIDReblog, Emoji: emojiReblog})
	}
	// a status doesn't say whether its author is followed, keep a ➕ as it is
	follow, err := c.Main.Bridge.DB.Reaction.GetByIDWithoutMessagePart(ctx, key.Receiver, msgID, me.Sender, emojiIDFollow)
	if err != nil {
		zerolog.Ctx(ctx).Err(err).Msg("Failed to look up follow reaction")
		return nil
	} else if follow != nil {
		user.Reactions = append(user.Reactions, &bridgev2.BackfillReaction{Sender: me, EmojiID: emojiIDFollow, Emoji: emojiFollow})
	}
	return &simplevent.ReactionSync{
		EventMeta:     simplevent.EventMeta{Type: bridgev2.RemoteEventReactionSync, PortalKey: key, Sender: me},
		TargetMessage: msgID,
		Reactions: &bridgev2.ReactionSyncData{
			Users: map[networkid.UserID]*bridgev2.ReactionSyncUser{me.Sender: user},
		},
	}
}

func (c *MastodonClient) handleExistingStatus(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, existing []*database.Message, st *api.Status,
) (bridgev2.UpsertResult, error) {
	var res bridgev2.UpsertResult
	orig := original(st)
	meta := existing[0].Metadata.(*MessageMetadata)
	if !orig.EditedAt.IsZero() && orig.EditedAt.After(meta.EditedAt) {
		for _, part := range existing {
			part.Metadata.(*MessageMetadata).EditedAt = orig.EditedAt
		}
		res.SaveParts = true
		res.SubEvents = append(res.SubEvents, &simplevent.Message[*api.Status]{
			EventMeta: simplevent.EventMeta{
				Type:      bridgev2.RemoteEventEdit,
				PortalKey: portal.PortalKey,
				Sender:    c.sender(c.handleOf(&orig.Account)),
				Timestamp: orig.EditedAt,
			},
			Data:            st,
			ID:              existing[0].ID,
			TargetMessage:   existing[0].ID,
			ConvertEditFunc: c.convertStatusEdit,
		})
	}
	if sync := c.ownReactionSync(ctx, portal.PortalKey, existing[0].ID, orig); sync != nil {
		res.SubEvents = append(res.SubEvents, sync)
	}
	return res, nil
}

// handleEdit updates an edited status wherever it is shown; one never
// bridged stays out.
func (c *MastodonClient) handleEdit(ctx context.Context, st *api.Status) {
	for _, kind := range allKinds {
		part, err := c.Main.Bridge.DB.Message.GetFirstPartByID(ctx, c.UserLogin.ID, messageID(kind, st.ID))
		if err == nil && part != nil {
			c.queueStatus(ctx, part.Room.ID, st, "")
		}
	}
}

func (c *MastodonClient) handleDelete(ctx context.Context, statusID mastodon.ID) {
	for _, kind := range allKinds {
		part, err := c.Main.Bridge.DB.Message.GetFirstPartByID(ctx, c.UserLogin.ID, messageID(kind, statusID))
		if err != nil || part == nil {
			continue
		}
		c.UserLogin.QueueRemoteEvent(&simplevent.MessageRemove{
			EventMeta: simplevent.EventMeta{
				Type:      bridgev2.RemoteEventMessageRemove,
				PortalKey: part.Room,
				Sender:    c.sender(string(part.SenderID)),
			},
			TargetMessage: part.ID,
		})
	}
}

func (c *MastodonClient) handleNotification(ctx context.Context, n *api.Notification) {
	switch n.Type {
	case "mention", "quote":
		if n.Status == nil {
			return
		}
		if n.Status.Visibility == mastodon.VisibilityDirectMessage {
			c.routeStatus(ctx, n.Status)
		} else {
			c.queueStatus(ctx, portalNotifications, n.Status, "")
		}
		return
	case "favourite", "reblog", "follow", "follow_request", "poll":
	default:
		return
	}
	msgID := notificationMessageID(n.ID)
	c.UserLogin.QueueRemoteEvent(&simplevent.Message[*api.Notification]{
		EventMeta: simplevent.EventMeta{
			Type:         bridgev2.RemoteEventMessage,
			PortalKey:    c.portalKey(portalNotifications),
			CreatePortal: true,
			Sender:       c.sender(c.handleOf(&n.Account)),
			Timestamp:    n.CreatedAt,
			StreamOrder:  n.CreatedAt.UnixMilli(),
		},
		Data:               n,
		ID:                 msgID,
		ConvertMessageFunc: c.convertNotification,
	})
}

func (c *MastodonClient) convertNotification(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, n *api.Notification,
) (*bridgev2.ConvertedMessage, error) {
	c.updateGhost(ctx, &n.Account)
	var what string
	switch n.Type {
	case "favourite":
		what = "liked your post"
	case "reblog":
		what = "boosted your post"
	case "follow":
		what = "followed you"
	case "follow_request":
		what = "requested to follow you"
	case "poll":
		what = "Poll ended"
		if n.Account.ID != mastodon.ID(c.meta().AccountID) {
			what = "A poll you voted in ended"
		}
	}
	htmlBody := html.EscapeString(what)
	text := what
	meta := &MessageMetadata{}
	if n.Status != nil {
		st := original(n.Status)
		r := &contentRenderer{mentions: st.Mentions, pill: c.pill}
		_, excerpt, _ := renderContent(st.Content, r)
		excerpt = strings.ReplaceAll(excerpt, "\n", " ")
		if runes := []rune(excerpt); len(runes) > 140 {
			excerpt = string(runes[:140]) + "…"
		}
		htmlBody += fmt.Sprintf(`: <a href="%s">%s</a>`, html.EscapeString(st.URL), html.EscapeString(excerpt))
		text += ": " + excerpt + " " + st.URL
		if st.Poll != nil {
			pollHTML, pollText := renderPoll(st.Poll)
			htmlBody += pollHTML
			text += "\n" + pollText
		}
	}
	return &bridgev2.ConvertedMessage{Parts: []*bridgev2.ConvertedMessagePart{{
		Type: event.EventMessage,
		Content: &event.MessageEventContent{
			MsgType:       event.MsgNotice,
			Body:          text,
			Format:        event.FormatHTML,
			FormattedBody: htmlBody,
			Mentions:      &event.Mentions{},
		},
		DBMetadata: meta,
	}}}, nil
}

func renderPoll(poll *mastodon.Poll) (string, string) {
	state := "ends " + poll.ExpiresAt.UTC().Format("2006-01-02 15:04 UTC")
	if poll.Expired {
		state = "ended"
	} else if poll.ExpiresAt.IsZero() {
		state = "open"
	}
	h := fmt.Sprintf("<p>📊 Poll, %s, %d votes:</p><ul>", state, poll.VotesCount)
	t := fmt.Sprintf("📊 Poll, %s, %d votes:", state, poll.VotesCount)
	for _, opt := range poll.Options {
		h += fmt.Sprintf("<li>%s: %d</li>", html.EscapeString(opt.Title), opt.VotesCount)
		t += fmt.Sprintf("\n• %s: %d", opt.Title, opt.VotesCount)
	}
	return h + "</ul>", t
}

func (c *MastodonClient) pill(m *mastodon.Mention) id.UserID {
	h := handle(m.Acct, c.meta().Domain)
	if h == c.myHandle() {
		return c.UserLogin.UserMXID
	}
	return c.Main.Bridge.Matrix.FormatGhostMXID(networkid.UserID(h))
}

// textPart renders the text of a status: who boosted it, the content
// warning with the content as spoiler, the content, a quoted post and a
// poll as text.
func (c *MastodonClient) textPart(st *api.Status, kind string) *bridgev2.ConvertedMessagePart {
	orig := original(st)
	var h, t strings.Builder
	if st.Reblog != nil {
		name := html.EscapeString(cmpOr(st.Account.DisplayName, st.Account.Username))
		fmt.Fprintf(&h, "<p>🔁 <em>boosted by %s (@%s)</em></p>", name, html.EscapeString(c.handleOf(&st.Account)))
		fmt.Fprintf(&t, "🔁 boosted by %s (@%s)\n\n", cmpOr(st.Account.DisplayName, st.Account.Username), c.handleOf(&st.Account))
	}
	r := &contentRenderer{mentions: orig.Mentions, pill: c.pill, inline: orig.SpoilerText != ""}
	if kind == kindDM {
		r.strip = func(m *mastodon.Mention) bool { return true }
	}
	contentHTML, contentText, mentioned := renderContent(orig.Content, r)
	if orig.SpoilerText != "" {
		cw := html.EscapeString(orig.SpoilerText)
		fmt.Fprintf(&h, `<p>⚠️ <strong>%s</strong></p>`, cw)
		if contentHTML != "" {
			fmt.Fprintf(&h, `<p><span data-mx-spoiler="%s">%s</span></p>`, cw, contentHTML)
		}
		fmt.Fprintf(&t, "⚠️ %s\n\n", orig.SpoilerText)
	} else {
		h.WriteString(contentHTML)
	}
	t.WriteString(contentText)
	if q := orig.Quote; q != nil {
		if q.QuotedStatus != nil {
			qs := q.QuotedStatus
			qr := &contentRenderer{mentions: qs.Mentions, pill: c.pill, inline: true}
			qHTML, qText, _ := renderContent(qs.Content, qr)
			author := c.handleOf(&qs.Account)
			fmt.Fprintf(&h, `<blockquote><p><strong>%s</strong> (@%s):<br>%s<br><a href="%s">%s</a></p></blockquote>`,
				html.EscapeString(cmpOr(qs.Account.DisplayName, qs.Account.Username)), html.EscapeString(author),
				qHTML, html.EscapeString(qs.URL), html.EscapeString(qs.URL))
			fmt.Fprintf(&t, "\n\n> @%s: %s\n> %s", author, strings.ReplaceAll(qText, "\n", "\n> "), qs.URL)
		} else {
			h.WriteString("<blockquote><p>(quoted post not available)</p></blockquote>")
			t.WriteString("\n\n> (quoted post not available)")
		}
	}
	if orig.Poll != nil {
		pollHTML, pollText := renderPoll(orig.Poll)
		h.WriteString(pollHTML)
		t.WriteString("\n\n" + pollText)
	}
	if strings.TrimSpace(t.String()) == "" {
		return nil
	}
	return &bridgev2.ConvertedMessagePart{
		Type: event.EventMessage,
		Content: &event.MessageEventContent{
			MsgType:       event.MsgText,
			Body:          strings.TrimSpace(t.String()),
			Format:        event.FormatHTML,
			FormattedBody: h.String(),
			Mentions:      &event.Mentions{UserIDs: mentioned},
		},
	}
}

func cmpOr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func (c *MastodonClient) statusMeta(st *api.Status) *MessageMetadata {
	orig := original(st)
	meta := &MessageMetadata{
		StatusID:   string(orig.ID),
		Visibility: orig.Visibility,
		Author:     c.handleOf(&orig.Account),
		HasPoll:    orig.Poll != nil,
		EditedAt:   orig.EditedAt,
	}
	for _, m := range orig.Mentions {
		meta.Mentions = append(meta.Mentions, handle(m.Acct, c.meta().Domain))
	}
	return meta
}

func (c *MastodonClient) convertStatus(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, st *api.Status,
) (*bridgev2.ConvertedMessage, error) {
	orig := original(st)
	kind := portalKind(portal.ID)
	c.updateGhost(ctx, &orig.Account)
	cm := &bridgev2.ConvertedMessage{}
	if parent := inReplyTo(orig); parent != "" {
		cm.ReplyTo = &networkid.MessageOptionalPartID{MessageID: messageID(kind, parent)}
	}
	if text := c.textPart(st, kind); text != nil {
		text.DBMetadata = c.statusMeta(st)
		cm.Parts = append(cm.Parts, text)
	}
	for _, att := range orig.MediaAttachments {
		part, err := c.mediaPart(ctx, portal, intent, orig, &att)
		if err != nil {
			zerolog.Ctx(ctx).Err(err).Str("attachment_id", string(att.ID)).Msg("Failed to bridge attachment")
			part = &bridgev2.ConvertedMessagePart{
				ID:      networkid.PartID("m" + att.ID),
				Type:    event.EventMessage,
				Content: &event.MessageEventContent{MsgType: event.MsgNotice, Body: "Failed to bridge attachment " + att.URL},
			}
		}
		part.DBMetadata = c.statusMeta(st)
		cm.Parts = append(cm.Parts, part)
	}
	if len(cm.Parts) == 0 {
		return nil, fmt.Errorf("%w: status has no content", bridgev2.ErrIgnoringRemoteEvent)
	}
	return cm, nil
}

// convertStatusEdit replaces the text and adds or removes attachments;
// attachments still there stay as they are.
func (c *MastodonClient) convertStatusEdit(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, existing []*database.Message, st *api.Status,
) (*bridgev2.ConvertedEdit, error) {
	orig := original(st)
	edit := &bridgev2.ConvertedEdit{}
	byPart := map[networkid.PartID]*database.Message{}
	for _, part := range existing {
		byPart[part.PartID] = part
	}
	text := c.textPart(st, portalKind(portal.ID))
	switch {
	case text != nil && byPart[""] != nil:
		text.DBMetadata = c.statusMeta(st)
		edit.ModifiedParts = append(edit.ModifiedParts, text.ToEditPart(byPart[""]))
	case text != nil:
		text.DBMetadata = c.statusMeta(st)
		edit.AddedParts = &bridgev2.ConvertedMessage{Parts: []*bridgev2.ConvertedMessagePart{text}}
	case byPart[""] != nil:
		edit.DeletedParts = append(edit.DeletedParts, byPart[""])
	}
	keep := map[networkid.PartID]bool{"": true}
	for _, att := range orig.MediaAttachments {
		partID := networkid.PartID("m" + att.ID)
		keep[partID] = true
		if byPart[partID] != nil {
			continue
		}
		part, err := c.mediaPart(ctx, portal, intent, orig, &att)
		if err != nil {
			return nil, err
		}
		part.DBMetadata = c.statusMeta(st)
		if edit.AddedParts == nil {
			edit.AddedParts = &bridgev2.ConvertedMessage{}
		}
		edit.AddedParts.Parts = append(edit.AddedParts.Parts, part)
	}
	for _, part := range existing {
		if !keep[part.PartID] {
			edit.DeletedParts = append(edit.DeletedParts, part)
		}
	}
	return edit, nil
}

// maxDownload caps what the bridge downloads per attachment or avatar.
const maxDownload = 200 * 1024 * 1024

func (c *MastodonClient) download(ctx context.Context, url string) ([]byte, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("User-Agent", c.API.UserAgent)
	resp, err := c.API.Do(req)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("downloading %s: HTTP %d", url, resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxDownload+1))
	if err != nil {
		return nil, "", err
	} else if len(data) > maxDownload {
		return nil, "", fmt.Errorf("%s is larger than %d bytes", url, maxDownload)
	}
	return data, resp.Header.Get("Content-Type"), nil
}

func (c *MastodonClient) mediaPart(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, st *api.Status, att *mastodon.Attachment,
) (*bridgev2.ConvertedMessagePart, error) {
	link := cmpOr(att.URL, att.RemoteURL)
	data, mimeType, err := c.download(ctx, link)
	if err != nil {
		return nil, err
	}
	fileName := path.Base(link)
	if i := strings.IndexByte(fileName, '?'); i >= 0 {
		fileName = fileName[:i]
	}
	content := &event.MessageEventContent{
		MsgType: event.MsgFile,
		Body:    fileName,
		Info: &event.FileInfo{
			MimeType: mimeType,
			Size:     len(data),
			Width:    int(att.Meta.Original.Width),
			Height:   int(att.Meta.Original.Height),
		},
	}
	switch att.Type {
	case "image":
		content.MsgType = event.MsgImage
	case "gifv":
		content.MsgType = event.MsgVideo
		content.Info.MauGIF = true
	case "video":
		content.MsgType = event.MsgVideo
	case "audio":
		content.MsgType = event.MsgAudio
	}
	// the description is the alt text, the body of a Matrix media message
	if att.Description != "" {
		content.FileName = fileName
		content.Body = att.Description
	}
	content.URL, content.File, err = intent.UploadMedia(ctx, portal.MXID, data, fileName, mimeType)
	if err != nil {
		return nil, err
	}
	part := &bridgev2.ConvertedMessagePart{
		ID:      networkid.PartID("m" + att.ID),
		Type:    event.EventMessage,
		Content: content,
	}
	if st.Sensitive {
		// MSC4193 media spoilers
		part.Extra = map[string]any{"page.codeberg.everypizza.msc4193.spoiler": true}
		if st.SpoilerText != "" {
			part.Extra["page.codeberg.everypizza.msc4193.spoiler.reason"] = st.SpoilerText
		}
	}
	return part, nil
}

func (c *MastodonClient) updateGhost(ctx context.Context, acct *mastodon.Account) {
	ghost, err := c.Main.Bridge.GetGhostByID(ctx, networkid.UserID(c.handleOf(acct)))
	if err != nil {
		zerolog.Ctx(ctx).Err(err).Msg("Failed to get ghost")
		return
	}
	ghost.UpdateInfo(ctx, c.userInfo(acct))
}

func (c *MastodonClient) userInfo(acct *mastodon.Account) *bridgev2.UserInfo {
	avatar := acct.Avatar
	info := &bridgev2.UserInfo{
		Identifiers: []string{"mastodon:@" + c.handleOf(acct)},
		Name:        ptr.Ptr(cmpOr(acct.DisplayName, acct.Username)),
		IsBot:       ptr.Ptr(acct.Bot),
	}
	if avatar != "" {
		info.Avatar = &bridgev2.Avatar{
			ID: networkid.AvatarID(avatar),
			Get: func(ctx context.Context) ([]byte, error) {
				data, _, err := c.download(ctx, avatar)
				return data, err
			},
		}
	}
	return info
}
