// Package connector is the bridgev2 network connector for Mastodon: a
// client of the user's account through the Mastodon client API.
package connector

import (
	"context"
	"time"

	up "go.mau.fi/util/configupgrade"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/commands"
	"maunium.net/go/mautrix/bridgev2/database"
)

type MastodonConnector struct {
	Bridge *bridgev2.Bridge
}

var _ bridgev2.NetworkConnector = (*MastodonConnector)(nil)

func (mc *MastodonConnector) GetName() bridgev2.BridgeName {
	return bridgev2.BridgeName{
		DisplayName:          "Mastodon",
		NetworkURL:           "https://joinmastodon.org",
		NetworkID:            "mastodon",
		BeeperBridgeType:     "mastodon-bridge",
		DefaultPort:          29338,
		DefaultCommandPrefix: "!mastodon",
	}
}

func (mc *MastodonConnector) Init(bridge *bridgev2.Bridge) {
	mc.Bridge = bridge
	bridge.Commands.(*commands.Processor).AddHandlers(cmdFollow, cmdUnfollow, cmdPost)
}

func (mc *MastodonConnector) Start(ctx context.Context) error {
	return nil
}

func (mc *MastodonConnector) GetConfig() (example string, data any, upgrader up.Upgrader) {
	return "{}", nil, nil
}

func (mc *MastodonConnector) GetDBMetaTypes() database.MetaTypes {
	return database.MetaTypes{
		Portal:    nil,
		Ghost:     nil,
		Message:   func() any { return &MessageMetadata{} },
		Reaction:  nil,
		UserLogin: func() any { return &UserLoginMetadata{} },
	}
}

type UserLoginMetadata struct {
	// API base URL, e.g. https://example.social
	Server       string `json:"server"`
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	Token        string `json:"token"`
	AccountID    string `json:"account_id"`
	// the server's own domain, part of local handles; can differ from the
	// API host
	Domain string `json:"domain"`
	// newest home feed status and notification bridged, where catching up
	// starts after downtime
	HomeSince  string `json:"home_since,omitempty"`
	NotifSince string `json:"notif_since,omitempty"`
	// the first sync (recent timeline, own posts, direct messages) is done
	Synced bool `json:"synced,omitempty"`
}

var _ database.MetaMerger = (*UserLoginMetadata)(nil)

// CopyFrom takes over a new login of the same account. It goes on where the
// old one was instead of syncing from scratch.
func (m *UserLoginMetadata) CopyFrom(other any) {
	homeSince, notifSince, synced := m.HomeSince, m.NotifSince, m.Synced
	*m = *other.(*UserLoginMetadata)
	m.HomeSince, m.NotifSince, m.Synced = homeSince, notifSince, synced
}

type MessageMetadata struct {
	// the status replies and reactions act on: the original of a boost
	StatusID   string `json:"status_id"`
	Visibility string `json:"visibility,omitempty"`
	// handles of the author and the accounts the status mentions, a reply
	// mentions them
	Author   string   `json:"author,omitempty"`
	Mentions []string `json:"mentions,omitempty"`
	// whether the status has a poll, which an edit through the API would drop
	HasPoll  bool      `json:"has_poll,omitempty"`
	EditedAt time.Time `json:"edited_at,omitzero"`
	// mentions the bridge put before the text the user wrote, kept on edits
	Prefix string `json:"prefix,omitempty"`
	// the Matrix message is "post <text>", edits of it start with that too
	PostCommand bool `json:"post_command,omitempty"`
}
