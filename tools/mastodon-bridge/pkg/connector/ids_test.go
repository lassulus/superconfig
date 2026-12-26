package connector

import (
	"slices"
	"testing"

	"maunium.net/go/mautrix/bridgev2/networkid"
)

func TestHandle(t *testing.T) {
	for acct, want := range map[string]string{
		"Bob":                 "bob@example.social",
		"@bob":                "bob@example.social",
		"Carol@Other.Example": "carol@other.example",
	} {
		if got := handle(acct, "Example.Social"); got != want {
			t.Errorf("handle(%q) = %q, want %q", acct, got, want)
		}
	}
	if got := lookupAcct("bob@example.social", "example.social"); got != "bob" {
		t.Errorf("local lookup: %q", got)
	}
	if got := lookupAcct("carol@other.example", "example.social"); got != "carol@other.example" {
		t.Errorf("remote lookup: %q", got)
	}
}

func TestMessageIDs(t *testing.T) {
	if got := messageID(kindTimeline, "123"); got != "tl:123" {
		t.Errorf("timeline: %q", got)
	}
	if messageID(kindTimeline, "123") == messageID(kindNotifications, "123") {
		t.Error("the same status in two rooms must have two IDs")
	}
	if got := notificationMessageID("9"); got != "notif:n9" {
		t.Errorf("notification: %q", got)
	}
}

func TestPortalKinds(t *testing.T) {
	for id, want := range map[string]string{
		portalTimeline:      kindTimeline,
		portalPosts:         kindPosts,
		portalNotifications: kindNotifications,
		"dm:bob@x.y":        kindDM,
		"other":             "",
	} {
		if got := portalKind(networkid.PortalID(id)); got != want {
			t.Errorf("portalKind(%q) = %q, want %q", id, got, want)
		}
	}
}

func TestDMPortalID(t *testing.T) {
	a := dmPortalID([]string{"carol@other.example", "bob@example.social", "bob@example.social"})
	b := dmPortalID([]string{"bob@example.social", "carol@other.example"})
	if a != b || a != "dm:bob@example.social,carol@other.example" {
		t.Errorf("got %q and %q", a, b)
	}
	if got := dmParticipants(a); !slices.Equal(got, []string{"bob@example.social", "carol@other.example"}) {
		t.Errorf("participants: %v", got)
	}
	if got := dmParticipants(portalTimeline); got != nil {
		t.Errorf("timeline participants: %v", got)
	}
}
