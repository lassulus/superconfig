package connector

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/ptr"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"rocketchat-bridge/pkg/emoji"
	"rocketchat-bridge/pkg/rocketchat"
)

func (c *RocketClient) convertMessage(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, msg *rocketchat.Message,
) (*bridgev2.ConvertedMessage, error) {
	cm := &bridgev2.ConvertedMessage{}
	if msg.ThreadID != "" {
		cm.ThreadRoot = ptr.Ptr(networkid.MessageID(msg.ThreadID))
	}
	newMeta := func() *MessageMetadata {
		meta := &MessageMetadata{HasReactions: len(msg.Reactions) > 0}
		if msg.EditedAt != nil {
			meta.EditedAt = msg.EditedAt.UnixMilli()
		}
		return meta
	}
	if msg.Type != "" {
		cm.Parts = append(cm.Parts, &bridgev2.ConvertedMessagePart{
			Type:       event.EventMessage,
			Content:    &event.MessageEventContent{MsgType: event.MsgNotice, Body: renderSystemMessage(msg)},
			DBMetadata: newMeta(),
		})
		return cm, nil
	}

	if text := c.textPart(ctx, msg); text != nil {
		text.DBMetadata = newMeta()
		cm.Parts = append(cm.Parts, text)
	}
	for i, att := range msg.Attachments {
		if replyTo := quotedMessageID(att.MessageLink); replyTo != "" {
			if cm.ReplyTo == nil {
				cm.ReplyTo = &networkid.MessageOptionalPartID{MessageID: networkid.MessageID(replyTo)}
			}
			continue
		}
		var part *bridgev2.ConvertedMessagePart
		if isFile(&att) {
			var err error
			part, err = c.filePart(ctx, portal, intent, msg, &att)
			if err != nil {
				zerolog.Ctx(ctx).Err(err).Str("file_id", att.FileID).Msg("Failed to bridge file")
				part = noticePart("Failed to bridge file " + att.Title)
			}
			part.ID = networkid.PartID("file-" + att.FileID)
		} else {
			part = attachmentTextPart(&att)
			if part == nil {
				continue
			}
		}
		if part.ID == "" || part.ID == "file-" {
			part.ID = networkid.PartID("att-" + strconv.Itoa(i))
		}
		part.DBMetadata = newMeta()
		cm.Parts = append(cm.Parts, part)
	}
	if len(cm.Parts) == 0 {
		return nil, fmt.Errorf("%w: message has no content", bridgev2.ErrIgnoringRemoteEvent)
	}
	return cm, nil
}

func (c *RocketClient) convertEdit(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, existing []*database.Message, msg *rocketchat.Message,
) (*bridgev2.ConvertedEdit, error) {
	text := c.textPart(ctx, msg)
	var existingText *database.Message
	for _, part := range existing {
		if part.PartID == "" {
			existingText = part
		}
	}
	switch {
	case text != nil && existingText != nil:
		return &bridgev2.ConvertedEdit{ModifiedParts: []*bridgev2.ConvertedEditPart{text.ToEditPart(existingText)}}, nil
	case text != nil:
		return &bridgev2.ConvertedEdit{AddedParts: &bridgev2.ConvertedMessage{Parts: []*bridgev2.ConvertedMessagePart{text}}}, nil
	case existingText != nil:
		return &bridgev2.ConvertedEdit{DeletedParts: []*database.Message{existingText}}, nil
	default:
		return nil, bridgev2.ErrIgnoringRemoteEvent
	}
}

func renderSystemMessage(msg *rocketchat.Message) string {
	switch msg.Type {
	case "e2e":
		return "Encrypted message, the bridge can't read it"
	case "discussion-created":
		return "Started a discussion: " + msg.Msg
	case "message_pinned":
		return "Pinned a message"
	case "videoconf":
		return "Started a video call"
	default:
		return ""
	}
}

func noticePart(text string) *bridgev2.ConvertedMessagePart {
	return &bridgev2.ConvertedMessagePart{
		Type:    event.EventMessage,
		Content: &event.MessageEventContent{MsgType: event.MsgNotice, Body: text},
	}
}

// Replies outside threads are quotes: the text starts with an empty link to
// the quoted message, which Rocket.Chat turns into an attachment.
var quoteLinkRegex = regexp.MustCompile(`\[\s*\]\([^)\s]*[?&]msg=[^)\s]*\)\s*`)

func quotedMessageID(link string) string {
	if link == "" {
		return ""
	}
	parsed, err := url.Parse(link)
	if err != nil {
		return ""
	}
	return parsed.Query().Get("msg")
}

func (c *RocketClient) textPart(ctx context.Context, msg *rocketchat.Message) *bridgev2.ConvertedMessagePart {
	body := strings.TrimSpace(quoteLinkRegex.ReplaceAllString(msg.Msg, ""))
	if body == "" {
		return nil
	}
	content := &event.MessageEventContent{
		MsgType:  event.MsgText,
		Body:     emoji.ReplaceShortcodes(body),
		Mentions: &event.Mentions{},
	}
	if len(msg.MD) > 0 {
		r := &mdRenderer{c: c, ctx: ctx, msg: msg, mentions: content.Mentions}
		formatted := strings.TrimSpace(r.blocks(msg.MD))
		if r.formatted && formatted != "" {
			content.Format = event.FormatHTML
			content.FormattedBody = formatted
		}
	}
	if msg.Alias != "" && msg.Alias != msg.User.Username {
		// integrations post under a bot user with a per-message name
		content.EnsureHasHTML()
		content.Body = msg.Alias + ": " + content.Body
		content.FormattedBody = "<strong>" + html.EscapeString(msg.Alias) + "</strong>: " + content.FormattedBody
	}
	return &bridgev2.ConvertedMessagePart{Type: event.EventMessage, Content: content}
}

func isFile(att *rocketchat.Attachment) bool {
	return att.Type == "file" || att.ImageURL != "" || att.VideoURL != "" || att.AudioURL != ""
}

// attachmentTextPart renders attachments that aren't files, as integrations
// post them.
func attachmentTextPart(att *rocketchat.Attachment) *bridgev2.ConvertedMessagePart {
	var lines []string
	for _, line := range []string{att.Title, att.Text, att.Description} {
		if line != "" {
			lines = append(lines, line)
		}
	}
	if len(lines) == 0 {
		return nil
	}
	part := noticePart(emoji.ReplaceShortcodes(strings.Join(lines, "\n")))
	if att.Title != "" && att.TitleLink != "" {
		part.Content.Format = event.FormatHTML
		escaped := make([]string, len(lines))
		for i, line := range lines {
			escaped[i] = html.EscapeString(line)
		}
		escaped[0] = fmt.Sprintf(`<a href="%s">%s</a>`, html.EscapeString(att.TitleLink), escaped[0])
		part.Content.FormattedBody = strings.Join(escaped, "<br>")
	}
	return part
}

func (c *RocketClient) filePart(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, msg *rocketchat.Message, att *rocketchat.Attachment,
) (*bridgev2.ConvertedMessagePart, error) {
	if len(att.Encryption) > 0 && string(att.Encryption) != "null" {
		return noticePart("Encrypted file, the bridge can't read it"), nil
	}
	content := &event.MessageEventContent{
		MsgType: event.MsgFile,
		Body:    att.Title,
		Info:    &event.FileInfo{},
	}
	link := att.TitleLink
	switch {
	case att.ImageURL != "":
		content.MsgType = event.MsgImage
		content.Info.MimeType, content.Info.Size = att.ImageType, int(att.ImageSize)
		if att.ImageDimensions != nil {
			content.Info.Width, content.Info.Height = att.ImageDimensions.Width, att.ImageDimensions.Height
		}
		if link == "" {
			link = att.ImageURL
		}
	case att.VideoURL != "":
		content.MsgType = event.MsgVideo
		content.Info.MimeType, content.Info.Size = att.VideoType, int(att.VideoSize)
		if link == "" {
			link = att.VideoURL
		}
	case att.AudioURL != "":
		content.MsgType = event.MsgAudio
		content.Info.MimeType, content.Info.Size = att.AudioType, int(att.AudioSize)
		if link == "" {
			link = att.AudioURL
		}
	}
	for _, file := range msg.Files {
		if file.ID == att.FileID {
			content.Body = file.Name
			if content.Info.MimeType == "" {
				content.Info.MimeType = file.Type
			}
		}
	}
	if link == "" {
		return nil, fmt.Errorf("attachment has no link")
	}
	data, mimeType, err := c.API.Download(ctx, link)
	if err != nil {
		return nil, err
	}
	if content.Info.MimeType == "" {
		content.Info.MimeType = mimeType
	}
	content.Info.Size = len(data)
	if content.Body == "" {
		content.Body = "file"
	}
	if att.Description != "" {
		content.FileName = content.Body
		content.Body = att.Description
	}
	content.URL, content.File, err = intent.UploadMedia(ctx, portal.MXID, data, content.Body, content.Info.MimeType)
	if err != nil {
		return nil, err
	}
	return &bridgev2.ConvertedMessagePart{Type: event.EventMessage, Content: content}, nil
}

// mdRenderer renders the syntax tree Rocket.Chat parsed a message into
// (Message.MD) as Matrix HTML.
type mdRenderer struct {
	c        *RocketClient
	ctx      context.Context
	msg      *rocketchat.Message
	mentions *event.Mentions
	// whether there is anything beyond plain text, otherwise the HTML is left out
	formatted bool
}

func isBlockNode(nodeType string) bool {
	switch nodeType {
	case "CODE", "QUOTE", "BLOCKQUOTE", "HEADING", "UNORDERED_LIST", "ORDERED_LIST", "TASKS", "TABLE", "KATEX", "HORIZONTAL_RULE":
		return true
	}
	return false
}

func (r *mdRenderer) blocks(nodes []rocketchat.Node) string {
	var out strings.Builder
	prevBlock := true
	for _, node := range nodes {
		block := isBlockNode(node.Type)
		if !block && !prevBlock {
			out.WriteString("<br>")
		}
		out.WriteString(r.node(&node))
		prevBlock = block
	}
	return out.String()
}

func decodeNodes(raw json.RawMessage) []rocketchat.Node {
	var nodes []rocketchat.Node
	if json.Unmarshal(raw, &nodes) == nil {
		return nodes
	}
	var node rocketchat.Node
	if json.Unmarshal(raw, &node) == nil && node.Type != "" {
		return []rocketchat.Node{node}
	}
	return nil
}

func (r *mdRenderer) inline(raw json.RawMessage) string {
	var out strings.Builder
	for _, node := range decodeNodes(raw) {
		out.WriteString(r.node(&node))
	}
	return out.String()
}

// plain returns the text of a PLAIN_TEXT node (or a list of them).
func plain(raw json.RawMessage) string {
	var text string
	if json.Unmarshal(raw, &text) == nil {
		return text
	}
	var out strings.Builder
	for _, node := range decodeNodes(raw) {
		out.WriteString(plain(node.Value))
	}
	return out.String()
}

func (r *mdRenderer) wrap(tag string, raw json.RawMessage) string {
	r.formatted = true
	return "<" + tag + ">" + r.inline(raw) + "</" + tag + ">"
}

func (r *mdRenderer) node(node *rocketchat.Node) string {
	switch node.Type {
	case "PLAIN_TEXT":
		return html.EscapeString(plain(node.Value))
	case "PARAGRAPH", "BIG_EMOJI":
		return r.inline(node.Value)
	case "LINE_BREAK":
		return ""
	case "BOLD":
		return r.wrap("strong", node.Value)
	case "ITALIC":
		return r.wrap("em", node.Value)
	case "STRIKE":
		return r.wrap("del", node.Value)
	case "SPOILER":
		r.formatted = true
		return "<span data-mx-spoiler>" + r.inline(node.Value) + "</span>"
	case "SPOILER_BLOCK":
		r.formatted = true
		return "<span data-mx-spoiler>" + r.blocks(decodeNodes(node.Value)) + "</span>"
	case "INLINE_CODE":
		r.formatted = true
		return "<code>" + html.EscapeString(plain(node.Value)) + "</code>"
	case "CODE":
		r.formatted = true
		var lines []string
		for _, line := range decodeNodes(node.Value) {
			lines = append(lines, plain(line.Value))
		}
		class := ""
		if node.Language != "" && node.Language != "none" {
			class = ` class="language-` + html.EscapeString(node.Language) + `"`
		}
		return "<pre><code" + class + ">" + html.EscapeString(strings.Join(lines, "\n")) + "</code></pre>"
	case "QUOTE", "BLOCKQUOTE":
		r.formatted = true
		return "<blockquote>" + r.blocks(decodeNodes(node.Value)) + "</blockquote>"
	case "HEADING":
		level := strconv.Itoa(min(max(node.Level, 1), 6))
		return r.wrap("h"+level, node.Value)
	case "UNORDERED_LIST", "ORDERED_LIST", "TASKS":
		r.formatted = true
		tag := "ul"
		items := decodeNodes(node.Value)
		if node.Type == "ORDERED_LIST" {
			tag = "ol"
			if len(items) > 0 && items[0].Number != nil && *items[0].Number != 1 {
				tag += ` start="` + strconv.Itoa(*items[0].Number) + `"`
			}
		}
		var out strings.Builder
		out.WriteString("<" + tag + ">")
		for _, item := range items {
			out.WriteString("<li>")
			if node.Type == "TASKS" {
				if item.Status {
					out.WriteString("☑ ")
				} else {
					out.WriteString("☐ ")
				}
			}
			out.WriteString(r.inline(item.Value))
			out.WriteString("</li>")
		}
		out.WriteString("</" + tag[:2] + ">")
		return out.String()
	case "LINK", "IMAGE":
		var link struct {
			Src   json.RawMessage `json:"src"`
			Label json.RawMessage `json:"label"`
		}
		_ = json.Unmarshal(node.Value, &link)
		src := plain(link.Src)
		label := r.inline(link.Label)
		if strings.TrimSpace(plain(link.Label)) == "" {
			if quotedMessageID(src) != "" {
				// the link of a quote, bridged as the reply
				return ""
			}
			label = html.EscapeString(src)
		}
		r.formatted = true
		return `<a href="` + html.EscapeString(src) + `">` + label + "</a>"
	case "MENTION_USER":
		return r.mention(plain(node.Value))
	case "MENTION_CHANNEL":
		return "#" + html.EscapeString(plain(node.Value))
	case "EMOJI":
		if node.Unicode != "" {
			return node.Unicode
		}
		if unicode := emoji.Unicode(node.ShortCode); unicode != "" {
			return unicode
		}
		return html.EscapeString(":" + node.ShortCode + ":")
	case "INLINE_KATEX", "KATEX":
		r.formatted = true
		var tex string
		_ = json.Unmarshal(node.Value, &tex)
		tag := "span"
		if node.Type == "KATEX" {
			tag = "div"
		}
		return fmt.Sprintf(`<%s data-mx-maths="%s"><code>%s</code></%s>`, tag, html.EscapeString(tex), html.EscapeString(tex), tag)
	case "COLOR":
		var color struct{ R, G, B int }
		_ = json.Unmarshal(node.Value, &color)
		return fmt.Sprintf("color:#%02x%02x%02x", color.R, color.G, color.B)
	case "TIMESTAMP":
		var ts struct {
			Timestamp string `json:"timestamp"`
		}
		_ = json.Unmarshal(node.Value, &ts)
		secs, err := strconv.ParseInt(ts.Timestamp, 10, 64)
		if err != nil {
			return html.EscapeString(ts.Timestamp)
		}
		return time.Unix(secs, 0).UTC().Format("2006-01-02 15:04 UTC")
	case "HORIZONTAL_RULE":
		r.formatted = true
		return "<hr>"
	case "TABLE":
		r.formatted = true
		var table struct {
			Header []rocketchat.Node `json:"header"`
			Rows   []rocketchat.Node `json:"rows"`
		}
		_ = json.Unmarshal(node.Value, &table)
		var out strings.Builder
		out.WriteString("<table><thead><tr>")
		for _, cell := range table.Header {
			out.WriteString("<th>" + r.inline(cell.Value) + "</th>")
		}
		out.WriteString("</tr></thead><tbody>")
		for _, row := range table.Rows {
			out.WriteString("<tr>")
			for _, cell := range decodeNodes(row.Value) {
				out.WriteString("<td>" + r.inline(cell.Value) + "</td>")
			}
			out.WriteString("</tr>")
		}
		out.WriteString("</tbody></table>")
		return out.String()
	default:
		if nodes := decodeNodes(node.Value); nodes != nil {
			return r.inline(node.Value)
		}
		return html.EscapeString(plain(node.Value))
	}
}

func (r *mdRenderer) mention(username string) string {
	text := html.EscapeString("@" + username)
	if username == "all" || username == "here" {
		r.mentions.Room = true
		return text
	}
	userID := ""
	for _, mention := range r.msg.Mentions {
		if mention.Username == username {
			userID = mention.ID
		}
	}
	if userID == "" {
		return text
	}
	var mxid id.UserID
	if userID == r.c.myID() {
		mxid = r.c.UserLogin.UserMXID
	} else {
		mxid = r.c.Main.Bridge.Matrix.FormatGhostMXID(networkid.UserID(userID))
	}
	r.formatted = true
	r.mentions.Add(mxid)
	return `<a href="` + mxid.URI().MatrixToURL() + `">` + text + "</a>"
}
