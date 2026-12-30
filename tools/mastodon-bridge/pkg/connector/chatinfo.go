package connector

import (
	"context"
	"fmt"
	"strings"

	"github.com/mattn/go-mastodon"
	"go.mau.fi/util/ptr"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
)

var _ bridgev2.IdentifierResolvingNetworkAPI = (*MastodonClient)(nil)

func (c *MastodonClient) GetChatInfo(ctx context.Context, portal *bridgev2.Portal) (*bridgev2.ChatInfo, error) {
	return c.chatInfo(portal.ID), nil
}

func (c *MastodonClient) chatInfo(portalID networkid.PortalID) *bridgev2.ChatInfo {
	me := "@" + c.myHandle()
	members := &bridgev2.ChatMemberList{MemberMap: bridgev2.ChatMemberMap{}}
	members.MemberMap.Set(bridgev2.ChatMember{EventSender: c.sender(c.myHandle()), Membership: event.MembershipJoin})
	info := &bridgev2.ChatInfo{Members: members, Type: ptr.Ptr(database.RoomTypeDefault)}
	switch portalID {
	case portalTimeline:
		info.Name = ptr.Ptr("Mastodon timeline")
		info.Topic = ptr.Ptr("Home timeline of " + me + ". 👍 likes, 🔁 boosts, ➕ follows the author, a reply is published as a reply. \"post <text>\" publishes a new post, \"follow @user@server\" and \"unfollow @user@server\" change who is shown here.")
	case portalPosts:
		info.Name = ptr.Ptr("Mastodon posts")
		info.Topic = ptr.Ptr("Every message here is PUBLISHED on Mastodon as a post of " + me + " with its default visibility. Posts from other apps show up here too.")
	case portalNotifications:
		info.Name = ptr.Ptr("Mastodon notifications")
		info.Topic = ptr.Ptr("Mentions, follows, likes, boosts and polls of " + me + ". A reply to a mention is published as a reply.")
	default:
		parts := dmParticipants(portalID)
		members.IsFull = true
		for _, h := range parts {
			members.MemberMap.Set(bridgev2.ChatMember{EventSender: c.sender(h), Membership: event.MembershipJoin})
		}
		info.Topic = ptr.Ptr("Direct messages of " + me + " with @" + strings.Join(parts, ", @") + " on Mastodon")
		if len(parts) == 1 {
			info.Type = ptr.Ptr(database.RoomTypeDM)
			members.OtherUserID = networkid.UserID(parts[0])
		} else {
			info.Type = ptr.Ptr(database.RoomTypeGroupDM)
			info.Name = ptr.Ptr(strings.Join(parts, ", "))
		}
	}
	return info
}

func (c *MastodonClient) GetUserInfo(ctx context.Context, ghost *bridgev2.Ghost) (*bridgev2.UserInfo, error) {
	acct, err := c.API.AccountLookup(ctx, lookupAcct(string(ghost.ID), c.meta().Domain))
	if err != nil {
		return nil, err
	}
	return c.userInfo(acct), nil
}

// findAccount finds an account through search, which makes the server fetch
// accounts it doesn't know yet.
func (c *MastodonClient) findAccount(ctx context.Context, identifier string) (*mastodon.Account, error) {
	h := handle(identifier, c.meta().Domain)
	results, err := c.API.Search(ctx, "@"+h, true)
	if err != nil {
		return nil, err
	}
	for _, acct := range results.Accounts {
		if c.handleOf(acct) == h {
			return acct, nil
		}
	}
	return nil, fmt.Errorf("no account @%s found", h)
}

// ResolveIdentifier finds an account for start-chat.
func (c *MastodonClient) ResolveIdentifier(ctx context.Context, identifier string, createChat bool) (*bridgev2.ResolveIdentifierResponse, error) {
	acct, err := c.findAccount(ctx, identifier)
	if err != nil {
		return nil, err
	}
	h := c.handleOf(acct)
	ghost, err := c.Main.Bridge.GetGhostByID(ctx, networkid.UserID(h))
	if err != nil {
		return nil, err
	}
	resp := &bridgev2.ResolveIdentifierResponse{
		Ghost:    ghost,
		UserID:   networkid.UserID(h),
		UserInfo: c.userInfo(acct),
	}
	if createChat {
		portalID := dmPortalID([]string{h})
		resp.Chat = &bridgev2.CreateChatResponse{PortalKey: c.portalKey(portalID), PortalInfo: c.chatInfo(portalID)}
	}
	return resp, nil
}

func (mc *MastodonConnector) GetCapabilities() *bridgev2.NetworkGeneralCapabilities {
	return &bridgev2.NetworkGeneralCapabilities{}
}

func (mc *MastodonConnector) GetBridgeInfoVersion() (info, capabilities int) {
	return 1, 2
}

// GetCapabilities describes what a post can be, with the limits of the
// user's server.
func (c *MastodonClient) GetCapabilities(ctx context.Context, portal *bridgev2.Portal) *event.RoomFeatures {
	caps := &event.RoomFeatures{
		ID: "de.lassul.mastodon.capabilities.2026_12_30",
		Formatting: event.FormattingFeatureMap{
			event.FmtUserLink:   event.CapLevelFullySupported,
			event.FmtInlineLink: event.CapLevelPartialSupport,
		},
		Reply:            event.CapLevelFullySupported,
		Thread:           event.CapLevelRejected,
		Edit:             event.CapLevelFullySupported,
		Delete:           event.CapLevelFullySupported,
		Reaction:         event.CapLevelFullySupported,
		AllowedReactions: []string{emojiFavourite, emojiReblog, emojiFollow},
	}
	instance := c.instance.Load()
	if instance == nil {
		return caps
	}
	conf := &instance.Configuration
	caps.MaxTextLength = conf.Statuses.MaxCharacters
	mimeTypes := map[string]event.CapabilitySupportLevel{}
	for _, mimeType := range conf.MediaAttachments.SupportedMIMETypes {
		mimeTypes[mimeType] = event.CapLevelFullySupported
	}
	files := func(maxSize int64) *event.FileFeatures {
		return &event.FileFeatures{
			MimeTypes:        mimeTypes,
			Caption:          event.CapLevelFullySupported,
			MaxCaptionLength: conf.MediaAttachments.DescriptionLimit,
			MaxSize:          maxSize,
		}
	}
	caps.File = event.FileFeatureMap{
		event.MsgImage:  files(conf.MediaAttachments.ImageSizeLimit),
		event.CapMsgGIF: files(conf.MediaAttachments.VideoSizeLimit),
		event.MsgVideo:  files(conf.MediaAttachments.VideoSizeLimit),
		event.MsgAudio:  files(conf.MediaAttachments.VideoSizeLimit),
	}
	caps.ID += fmt.Sprintf("+%d.%d.%d.%d.%d", conf.Statuses.MaxCharacters, conf.MediaAttachments.DescriptionLimit,
		conf.MediaAttachments.ImageSizeLimit, conf.MediaAttachments.VideoSizeLimit, len(mimeTypes))
	return caps
}
