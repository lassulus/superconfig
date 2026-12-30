package connector

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"

	"mastodon-bridge/pkg/api"
)

func TestFollow(t *testing.T) {
	var posted []string
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/v2/search", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("resolve") != "true" {
			t.Error("search must resolve accounts the server doesn't know yet")
		}
		// search also returns similar names
		_, _ = w.Write([]byte(`{"accounts": [
			{"id": "1", "acct": "bobby@other.example"},
			{"id": "2", "acct": "Bob@other.example"},
			{"id": "3", "acct": "carol"},
			{"id": "4", "acct": "blocker"}
		]}`))
	})
	mux.HandleFunc("POST /api/v1/accounts/{id}/{action}", func(w http.ResponseWriter, r *http.Request) {
		posted = append(posted, r.PathValue("action")+" "+r.PathValue("id"))
		switch r.PathValue("id") {
		case "2":
			_, _ = w.Write([]byte(`{"id": "2", "following": false, "requested": true}`))
		case "4":
			w.WriteHeader(http.StatusForbidden)
			_, _ = w.Write([]byte(`{"error": "This action is not allowed"}`))
		default:
			_, _ = w.Write([]byte(`{"id": "3", "following": true}`))
		}
	})
	server := httptest.NewServer(mux)
	defer server.Close()
	c := &MastodonClient{
		UserLogin: &bridgev2.UserLogin{UserLogin: &database.UserLogin{
			ID:       "me@example.social",
			Metadata: &UserLoginMetadata{Domain: "example.social"},
		}},
		API: api.New(server.URL, "", "", "token"),
	}

	for _, tt := range []struct {
		do               func(string) (string, error)
		identifier, want string
	}{
		{func(s string) (string, error) { return c.follow(t.Context(), s) }, "@bob@other.example", "Sent a follow request to @bob@other.example"},
		{func(s string) (string, error) { return c.follow(t.Context(), s) }, "carol", "You follow @carol@example.social now"},
		{func(s string) (string, error) { return c.unfollow(t.Context(), s) }, "@carol@example.social", "You don't follow @carol@example.social any more"},
	} {
		if got, err := tt.do(tt.identifier); err != nil || got != tt.want {
			t.Errorf("%s: %q, %v, want %q", tt.identifier, got, err, tt.want)
		}
	}
	if _, err := c.follow(t.Context(), "@nobody@other.example"); err == nil {
		t.Error("an account that isn't in the results must not be followed")
	}
	_, err := c.follow(t.Context(), "blocker")
	var apiErr *mastodon.APIError
	if !errors.As(err, &apiErr) || apiErr.StatusCode != http.StatusForbidden {
		t.Errorf("refused follow: %v", err)
	}
	want := []string{"follow 2", "follow 3", "unfollow 3", "follow 4"}
	if len(posted) != len(want) {
		t.Fatalf("requests: %v, want %v", posted, want)
	}
	for i := range want {
		if posted[i] != want[i] {
			t.Errorf("requests: %v, want %v", posted, want)
		}
	}
}

func TestSplitCommand(t *testing.T) {
	for text, want := range map[string][2]string{
		"post hello  world":   {"post", "hello  world"},
		"Post Post Malone":    {"post", "Post Malone"},
		"post\nline\n\nother": {"post", "line\n\nother"},
		"post":                {"post", ""},
		"posting a lot":       {"posting", "a lot"},
		"":                    {"", ""},
	} {
		if command, rest := splitCommand(text); command != want[0] || rest != want[1] {
			t.Errorf("splitCommand(%q) = %q, %q, want %q", text, command, rest, want)
		}
	}
}

func TestLoginAgainKeepsPosition(t *testing.T) {
	meta := &UserLoginMetadata{Token: "old", HomeSince: "5", NotifSince: "6", Synced: true}
	meta.CopyFrom(&UserLoginMetadata{Token: "new", ClientID: "app"})
	if want := (UserLoginMetadata{Token: "new", ClientID: "app", HomeSince: "5", NotifSince: "6", Synced: true}); *meta != want {
		t.Errorf("%+v, want %+v", *meta, want)
	}
}
