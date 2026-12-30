package connector

import (
	"slices"
	"testing"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/id"
)

var testMentions = []mastodon.Mention{
	{URL: "https://example.social/@bob", Username: "bob", Acct: "bob"},
	{URL: "https://other.example/@carol", Username: "carol", Acct: "carol@other.example"},
}

func testPill(m *mastodon.Mention) id.UserID {
	return id.UserID("@mastodon_" + handle(m.Acct, "example.social") + ":lassul.us")
}

func TestRenderContent(t *testing.T) {
	content := `<p><span class="h-card"><a href="https://example.social/@bob" class="u-url mention">@<span>bob</span></a></span> look at ` +
		`<a href="https://example.com/a/very/long/path" rel="nofollow noopener" target="_blank"><span class="invisible">https://</span>` +
		`<span class="ellipsis">example.com/a/very</span><span class="invisible">/long/path</span></a> ` +
		`<a href="https://example.social/tags/go" class="mention hashtag" rel="tag">#<span>go</span></a> &amp; &lt;b&gt;</p>` +
		`<p>second<br>line</p>`
	r := &contentRenderer{mentions: testMentions, pill: testPill}
	gotHTML, gotText, mentioned := renderContent(content, r)
	wantHTML := `<p><a href="https://matrix.to/#/@mastodon_bob@example.social:lassul.us">@bob</a> look at ` +
		`<a href="https://example.com/a/very/long/path">example.com/a/very…</a> ` +
		`<a href="https://example.social/tags/go">#go</a> &amp; &lt;b&gt;</p><p>second<br>line</p>`
	if gotHTML != wantHTML {
		t.Errorf("html:\n got %s\nwant %s", gotHTML, wantHTML)
	}
	wantText := "@bob look at https://example.com/a/very/long/path #go & <b>\n\nsecond\nline"
	if gotText != wantText {
		t.Errorf("text:\n got %q\nwant %q", gotText, wantText)
	}
	if len(mentioned) != 1 || mentioned[0] != "@mastodon_bob@example.social:lassul.us" {
		t.Errorf("mentioned = %v", mentioned)
	}
}

func TestRenderContentStripsLeadingMentions(t *testing.T) {
	content := `<p><span class="h-card"><a href="https://example.social/@bob" class="u-url mention">@<span>bob</span></a></span> ` +
		`<span class="h-card"><a href="https://other.example/@carol" class="u-url mention">@<span>carol</span></a></span> ` +
		`hi, ask <span class="h-card"><a href="https://other.example/@carol" class="u-url mention">@<span>carol</span></a></span></p>`
	r := &contentRenderer{mentions: testMentions, pill: testPill, strip: func(*mastodon.Mention) bool { return true }}
	gotHTML, gotText, _ := renderContent(content, r)
	if gotText != "hi, ask @carol@other.example" {
		t.Errorf("text = %q", gotText)
	}
	wantHTML := `<p>hi, ask <a href="https://matrix.to/#/@mastodon_carol@other.example:lassul.us">@carol@other.example</a></p>`
	if gotHTML != wantHTML {
		t.Errorf("html:\n got %s\nwant %s", gotHTML, wantHTML)
	}
	// a post of only mentions leaves nothing
	r = &contentRenderer{mentions: testMentions, pill: testPill, strip: func(*mastodon.Mention) bool { return true }}
	if gotHTML, gotText, _ = renderContent(`<p><a href="https://example.social/@bob" class="u-url mention">@bob</a></p>`, r); gotHTML != "" || gotText != "" {
		t.Errorf("only mentions: %q %q", gotHTML, gotText)
	}
}

func TestRenderContentDropsQuoteFallback(t *testing.T) {
	r := &contentRenderer{pill: testPill}
	gotHTML, gotText, _ := renderContent(`<p class="quote-inline">RE: <a href="https://example.social/@a/1">example.social/@a/1</a></p><p>my take</p>`, r)
	if gotHTML != "<p>my take</p>" || gotText != "my take" {
		t.Errorf("got %q %q", gotHTML, gotText)
	}
}

func TestRenderContentInline(t *testing.T) {
	r := &contentRenderer{inline: true, pill: testPill}
	gotHTML, gotText, _ := renderContent(`<p>one</p><p>two</p>`, r)
	if gotHTML != "one<br><br>two" || gotText != "one\n\ntwo" {
		t.Errorf("got %q %q", gotHTML, gotText)
	}
}

func TestToMastodonText(t *testing.T) {
	pill := func(mxid id.UserID) string {
		switch mxid {
		case "@mastodon_bob=40example.social:lassul.us":
			return "bob@example.social"
		case "@user:lassul.us":
			return "me@example.social"
		}
		return ""
	}
	got := toMastodonText("ignored", `<b>hey</b> <a href="https://matrix.to/#/@mastodon_bob=40example.social:lassul.us">Bob</a>, `+
		`<a href="https://matrix.to/#/@user:lassul.us">me</a> see <a href="https://example.com">this</a> https://x.example`, true, pill)
	want := "hey @bob@example.social, @me@example.social see this (https://example.com) https://x.example"
	if got != want {
		t.Errorf("got %q\nwant %q", got, want)
	}
	if got = toMastodonText("ignored", `hi <a href="mailto:bob@example.social">@bob@example.social</a>`, true, pill); got != "hi @bob@example.social" {
		t.Errorf("linked handle: %q", got)
	}
	if got = toMastodonText("  plain @bob  ", "", false, pill); got != "plain @bob" {
		t.Errorf("plain: %q", got)
	}
}

func TestMentionPrefix(t *testing.T) {
	if got := mentionPrefix([]string{"bob@example.social", "carol@other.example"}); got != "@bob@example.social @carol@other.example " {
		t.Errorf("got %q", got)
	}
	if got := mentionPrefix(nil); got != "" {
		t.Errorf("empty: %q", got)
	}
}

func TestUnexpectedRecipients(t *testing.T) {
	allowed := []string{"bob@example.social", "me@example.social"}
	for text, want := range map[string][]string{
		// Ruby's [:word:] has only decimal and letter numbers, not ² or ①
		"m²@carol": {"carol@example.social"},
		"①@carol":  {"carol@example.social"},
		"hi @bob and @bob@example.social": nil,
		"hi @BOB@Example.Social":          nil,
		"tell @carol hello":               {"carol@example.social"},
		"cc @carol@other.example, @dave@other.example @carol@other.example": {"carol@other.example", "dave@other.example"},
		"mail me at me@example.social or a@b.c":                             nil,
		"see https://example.social/@carol":                                 nil,
		"(@carol@other.example)":                                            {"carol@other.example"},
		"x=@carol":                                                          nil,
		"@carol.d-e_f@sub.other.example.":                                   {"carol.d-e_f@sub.other.example"},
		"ümlaut@carol":                                                      nil,
	} {
		if got := unexpectedRecipients(text, "example.social", allowed); !slices.Equal(got, want) {
			t.Errorf("%q: got %v, want %v", text, got, want)
		}
	}
}

func TestReplyVisibility(t *testing.T) {
	for _, tc := range []struct{ wanted, parent, want string }{
		{"public", "public", "public"},
		{"public", "unlisted", "unlisted"},
		{"public", "private", "private"},
		{"public", "direct", "direct"},
		{"private", "public", "private"},
		{"unlisted", "private", "private"},
		{"", "private", "private"},
		{"", "", ""},
		{"unlisted", "", "unlisted"},
		{"direct", "public", "direct"},
	} {
		if got := replyVisibility(tc.wanted, tc.parent); got != tc.want {
			t.Errorf("replyVisibility(%q, %q) = %q, want %q", tc.wanted, tc.parent, got, tc.want)
		}
	}
}

func TestPostLength(t *testing.T) {
	if got := postLength("@bob@example.social hi https://example.com/very/long/link/that/is/long", "cw", 23); got != len("@bob hi ")+23+2 {
		t.Errorf("got %d", got)
	}
	if got := postLength("äöü 👍", "", 23); got != 5 {
		t.Errorf("runes: got %d", got)
	}
}
