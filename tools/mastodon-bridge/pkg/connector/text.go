package connector

import (
	"context"
	"fmt"
	"html"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"github.com/mattn/go-mastodon"
	xhtml "golang.org/x/net/html"
	"golang.org/x/net/html/atom"
	"maunium.net/go/mautrix/format"
	"maunium.net/go/mautrix/id"
)

// contentRenderer turns the HTML of a status into Matrix HTML and plain text.
type contentRenderer struct {
	mentions []mastodon.Mention
	// pill returns the Matrix user of a mentioned account, if there is one
	pill func(m *mastodon.Mention) id.UserID
	// strip tells whether a mention at the very start of the post is left
	// out (the recipients of a direct message)
	strip func(m *mastodon.Mention) bool
	// paragraphs as line breaks, for content inside a spoiler span
	inline bool

	html, text strings.Builder
	leading    bool
	mentioned  []id.UserID
	blocks     int
}

func hasClass(n *xhtml.Node, class string) bool {
	for _, attr := range n.Attr {
		if attr.Key == "class" && slices.Contains(strings.Fields(attr.Val), class) {
			return true
		}
	}
	return false
}

func attr(n *xhtml.Node, key string) string {
	for _, a := range n.Attr {
		if a.Key == key {
			return a.Val
		}
	}
	return ""
}

// visibleText is the text Mastodon shows for a link: without the parts it
// hides (class invisible) and with … where it shortens.
func visibleText(n *xhtml.Node) string {
	var out strings.Builder
	var walk func(*xhtml.Node)
	walk = func(n *xhtml.Node) {
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			switch {
			case c.Type == xhtml.TextNode:
				out.WriteString(c.Data)
			case c.Type == xhtml.ElementNode && hasClass(c, "invisible"):
			case c.Type == xhtml.ElementNode && hasClass(c, "ellipsis"):
				walk(c)
				out.WriteString("…")
			default:
				walk(c)
			}
		}
	}
	walk(n)
	return out.String()
}

func (r *contentRenderer) findMention(n *xhtml.Node) *mastodon.Mention {
	href := attr(n, "href")
	for i := range r.mentions {
		if r.mentions[i].URL == href {
			return &r.mentions[i]
		}
	}
	text := strings.TrimPrefix(visibleText(n), "@")
	for i := range r.mentions {
		if strings.EqualFold(r.mentions[i].Username, text) || strings.EqualFold(r.mentions[i].Acct, text) {
			return &r.mentions[i]
		}
	}
	return nil
}

var formattingTags = map[atom.Atom]bool{
	atom.B: true, atom.Strong: true, atom.I: true, atom.Em: true, atom.U: true, atom.Del: true, atom.S: true,
	atom.Code: true, atom.Pre: true, atom.Blockquote: true, atom.Ul: true, atom.Ol: true, atom.Li: true,
	atom.H1: true, atom.H2: true, atom.H3: true, atom.H4: true, atom.H5: true, atom.H6: true, atom.Sub: true, atom.Sup: true,
}

var blockTags = map[atom.Atom]bool{
	atom.Pre: true, atom.Blockquote: true, atom.Ul: true, atom.Ol: true, atom.Li: true,
	atom.H1: true, atom.H2: true, atom.H3: true, atom.H4: true, atom.H5: true, atom.H6: true,
}

func (r *contentRenderer) newline(n int) {
	if r.text.Len() == 0 {
		return
	}
	trimmed := strings.TrimRight(r.text.String(), " \n")
	r.text.Reset()
	r.text.WriteString(trimmed)
	r.text.WriteString(strings.Repeat("\n", n))
}

func (r *contentRenderer) children(n *xhtml.Node) {
	for c := n.FirstChild; c != nil; c = c.NextSibling {
		r.node(c)
	}
}

func (r *contentRenderer) node(n *xhtml.Node) {
	switch n.Type {
	case xhtml.TextNode:
		data := n.Data
		if r.leading {
			data = strings.TrimLeftFunc(data, unicode.IsSpace)
			if data == "" {
				return
			}
			r.leading = false
		}
		r.html.WriteString(html.EscapeString(data))
		r.text.WriteString(data)
		return
	case xhtml.ElementNode:
	default:
		r.children(n)
		return
	}
	if hasClass(n, "quote-inline") {
		// the "RE: <link>" fallback of a quote, which is shown as quote
		return
	}
	switch n.DataAtom {
	case atom.P:
		if r.blocks > 0 {
			if r.inline {
				r.html.WriteString("<br><br>")
			}
			r.newline(2)
		}
		r.blocks++
		if !r.inline {
			r.html.WriteString("<p>")
		}
		r.children(n)
		if !r.inline {
			r.html.WriteString("</p>")
		}
	case atom.Br:
		if r.leading {
			return
		}
		r.html.WriteString("<br>")
		r.text.WriteString("\n")
	case atom.A:
		r.link(n)
	case atom.Span:
		if hasClass(n, "invisible") {
			return
		}
		r.children(n)
		if hasClass(n, "ellipsis") {
			r.html.WriteString("…")
			r.text.WriteString("…")
		}
	default:
		if !formattingTags[n.DataAtom] {
			r.children(n)
			return
		}
		r.leading = false
		if blockTags[n.DataAtom] {
			r.newline(1)
		}
		r.html.WriteString("<" + n.Data + ">")
		if n.DataAtom == atom.Li {
			r.text.WriteString("• ")
		}
		r.children(n)
		r.html.WriteString("</" + n.Data + ">")
		if blockTags[n.DataAtom] {
			r.newline(1)
		}
	}
}

func (r *contentRenderer) link(n *xhtml.Node) {
	href := attr(n, "href")
	if hasClass(n, "mention") && !hasClass(n, "hashtag") {
		if m := r.findMention(n); m != nil {
			if r.leading && r.strip != nil && r.strip(m) {
				return
			}
			r.leading = false
			text := "@" + m.Acct
			if mxid := r.pill(m); mxid != "" {
				r.mentioned = append(r.mentioned, mxid)
				href = mxid.URI().MatrixToURL()
			}
			fmt.Fprintf(&r.html, `<a href="%s">%s</a>`, html.EscapeString(href), html.EscapeString(text))
			r.text.WriteString(text)
			return
		}
	}
	r.leading = false
	text := visibleText(n)
	fmt.Fprintf(&r.html, `<a href="%s">%s</a>`, html.EscapeString(href), html.EscapeString(text))
	if hasClass(n, "hashtag") || hasClass(n, "mention") || href == "" {
		r.text.WriteString(text)
	} else {
		r.text.WriteString(href)
	}
}

// renderContent converts the HTML content of a status.
func renderContent(content string, r *contentRenderer) (htmlOut, text string, mentioned []id.UserID) {
	nodes, err := xhtml.ParseFragment(strings.NewReader(content), &xhtml.Node{Type: xhtml.ElementNode, Data: "div", DataAtom: atom.Div})
	if err != nil {
		return html.EscapeString(content), content, nil
	}
	r.leading = r.strip != nil
	for _, n := range nodes {
		r.node(n)
	}
	htmlOut = strings.ReplaceAll(r.html.String(), "<p></p>", "")
	return htmlOut, strings.TrimSpace(r.text.String()), r.mentioned
}

// toMastodonText converts a Matrix message to the plain text of a post:
// pills of ghosts and of the user become @user@domain mentions.
func toMastodonText(body, formattedBody string, isHTML bool, pill func(mxid id.UserID) string) string {
	if !isHTML {
		return strings.TrimSpace(body)
	}
	asIs := func(s string, _ format.Context) string { return s }
	parser := &format.HTMLParser{
		TabsToSpaces:           4,
		Newline:                "\n",
		HorizontalLine:         "\n---\n",
		BoldConverter:          asIs,
		ItalicConverter:        asIs,
		StrikethroughConverter: asIs,
		UnderlineConverter:     asIs,
		MonospaceConverter:     asIs,
		PillConverter: func(displayname, mxid, eventID string, ctx format.Context) string {
			if mxid != "" && mxid[0] == '@' {
				if acct := pill(id.UserID(mxid)); acct != "" {
					return "@" + acct
				}
			}
			return format.DefaultPillConverter(displayname, mxid, eventID, ctx)
		},
		LinkConverter: func(text, href string, ctx format.Context) string {
			// clients also take @user@domain for a mail address
			if text == href || strings.TrimPrefix(href, "mailto:") == strings.TrimPrefix(text, "@") {
				return text
			}
			return fmt.Sprintf("%s (%s)", text, href)
		},
		MonospaceBlockConverter: func(code, language string, ctx format.Context) string {
			return code
		},
	}
	return strings.TrimSpace(parser.Parse(formattedBody, format.NewContext(context.Background())))
}

// mentionRe is Account::MENTION_RE of Mastodon, without the lookbehind Go
// lacks (see mentionsIn).
var mentionRe = regexp.MustCompile(`@([a-zA-Z0-9_]+(?:[.\-]+[a-zA-Z0-9_]+)*)(?:@([\p{L}\p{M}\p{N}\p{Pc}ßς۽۾་〇]+(?:[.\-]+[\p{L}\p{M}\p{N}\p{Pc}ßς۽۾་〇]+)*))?`)

// mentionsIn returns the handles Mastodon will find as mentions in text:
// every one of them becomes a recipient of a direct post.
func mentionsIn(text, localDomain string) []string {
	var out []string
	for _, loc := range mentionRe.FindAllStringSubmatchIndex(text, -1) {
		if loc[0] > 0 {
			prev := []rune(text[:loc[0]])
			c := prev[len(prev)-1]
			if c == '=' || c == '/' || unicode.IsLetter(c) || unicode.IsDigit(c) || unicode.Is(unicode.Mn, c) || unicode.Is(unicode.Pc, c) {
				continue
			}
		}
		out = append(out, handle(text[loc[0]+1:loc[1]], localDomain))
	}
	return out
}

// unexpectedRecipients lists the accounts text mentions that aren't allowed
// to see it.
func unexpectedRecipients(text, localDomain string, allowed []string) []string {
	var out []string
	for _, h := range mentionsIn(text, localDomain) {
		if !slices.Contains(allowed, h) && !slices.Contains(out, h) {
			out = append(out, h)
		}
	}
	return out
}

// mentionPrefix is what goes before the text of a direct post or a reply so
// Mastodon delivers it: @user@domain for every handle.
func mentionPrefix(handles []string) string {
	var out strings.Builder
	for _, h := range handles {
		out.WriteString("@" + h + " ")
	}
	return out.String()
}

var visibilityRank = map[string]int{
	mastodon.VisibilityPublic:        0,
	mastodon.VisibilityUnlisted:      1,
	mastodon.VisibilityFollowersOnly: 2,
	mastodon.VisibilityDirectMessage: 3,
}

// replyVisibility is the visibility of a reply: what the user would use, but
// never wider than the parent's.
func replyVisibility(wanted, parent string) string {
	if _, ok := visibilityRank[parent]; !ok {
		return wanted
	}
	if r, ok := visibilityRank[wanted]; !ok || r < visibilityRank[parent] {
		return parent
	}
	return wanted
}

var urlRe = regexp.MustCompile(`https?://[^\s<>"]+`)

// postLength counts like Mastodon's StatusLengthValidator: a URL is
// urlLength characters, a mention only its username. It counts code points,
// which is never less than Mastodon's grapheme clusters.
func postLength(text, spoiler string, urlLength int) int {
	text = urlRe.ReplaceAllString(text, strings.Repeat("x", urlLength))
	text = mentionRe.ReplaceAllString(text, "@$1")
	return len([]rune(spoiler)) + len([]rune(text))
}
