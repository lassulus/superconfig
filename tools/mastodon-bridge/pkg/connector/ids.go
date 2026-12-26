package connector

import (
	"slices"
	"strings"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2/networkid"
)

// Every login has three fixed rooms plus one per set of direct message
// participants. Message IDs carry the kind of room, as the same status can
// show up in the timeline and in the notifications.
const (
	portalTimeline      = "timeline"
	portalPosts         = "posts"
	portalNotifications = "notifications"
	portalDMPrefix      = "dm:"
)

const (
	kindTimeline      = "tl"
	kindPosts         = "posts"
	kindNotifications = "notif"
	kindDM            = "dm"
)

var allKinds = []string{kindTimeline, kindPosts, kindNotifications, kindDM}

// handle is the full lowercase user@domain of an account, the ghost ID. Local
// accounts have no domain in acct, they get the server's own one.
func handle(acct, localDomain string) string {
	acct = strings.ToLower(strings.TrimPrefix(acct, "@"))
	if !strings.Contains(acct, "@") {
		acct += "@" + strings.ToLower(localDomain)
	}
	return acct
}

// lookupAcct is the acct the server knows a handle by: local accounts
// without the domain.
func lookupAcct(h, localDomain string) string {
	return strings.TrimSuffix(h, "@"+strings.ToLower(localDomain))
}

func messageID(kind string, statusID mastodon.ID) networkid.MessageID {
	return networkid.MessageID(kind + ":" + string(statusID))
}

// notificationMessageID is for notifications without a post of their own
// (follows, likes, boosts, polls).
func notificationMessageID(id mastodon.ID) networkid.MessageID {
	return networkid.MessageID(kindNotifications + ":n" + string(id))
}

func portalKind(portalID networkid.PortalID) string {
	switch {
	case portalID == portalTimeline:
		return kindTimeline
	case portalID == portalPosts:
		return kindPosts
	case portalID == portalNotifications:
		return kindNotifications
	case strings.HasPrefix(string(portalID), portalDMPrefix):
		return kindDM
	}
	return ""
}

// dmPortalID names the room of a set of participants (without the user),
// as Mastodon starts a new conversation for every thread.
func dmPortalID(participants []string) networkid.PortalID {
	sorted := slices.Clone(participants)
	slices.Sort(sorted)
	return networkid.PortalID(portalDMPrefix + strings.Join(slices.Compact(sorted), ","))
}

func dmParticipants(portalID networkid.PortalID) []string {
	rest, ok := strings.CutPrefix(string(portalID), portalDMPrefix)
	if !ok || rest == "" {
		return nil
	}
	return strings.Split(rest, ",")
}
