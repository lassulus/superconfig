package connector

import (
	"context"
	"net/url"
	"slices"
	"strings"

	"go.mau.fi/util/ptr"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"

	"rocketchat-bridge/pkg/rocketchat"
)

// member lists of big channels are cut off here, the other members appear
// when they write something
const maxMembers = 500

func (c *RocketClient) GetChatInfo(ctx context.Context, portal *bridgev2.Portal) (*bridgev2.ChatInfo, error) {
	room, err := c.room(ctx, string(portal.ID))
	if err != nil {
		return nil, err
	}
	return c.chatInfo(ctx, room)
}

func (c *RocketClient) chatInfo(ctx context.Context, room *rocketchat.Room) (*bridgev2.ChatInfo, error) {
	info := &bridgev2.ChatInfo{
		CanBackfill: true,
		ExtraUpdates: func(ctx context.Context, portal *bridgev2.Portal) bool {
			meta := portal.Metadata.(*PortalMetadata)
			changed := meta.Type != room.Type || meta.Name != room.Name
			meta.Type, meta.Name = room.Type, room.Name
			return changed
		},
	}
	members := &bridgev2.ChatMemberList{
		IsFull:    true,
		MemberMap: bridgev2.ChatMemberMap{},
	}
	info.Members = members
	members.MemberMap.Set(bridgev2.ChatMember{EventSender: c.sender(c.myID()), Membership: event.MembershipJoin})

	if room.Type == rocketchat.RoomTypeDirect {
		for i, uid := range room.UIDs {
			if i < len(room.Usernames) {
				c.rememberUser(uid, room.Usernames[i])
			}
			members.MemberMap.Set(bridgev2.ChatMember{EventSender: c.sender(uid), Membership: event.MembershipJoin})
		}
		members.TotalMemberCount = len(members.MemberMap)
		if len(room.UIDs) > 2 {
			info.Type = ptr.Ptr(database.RoomTypeGroupDM)
			others := slices.DeleteFunc(slices.Clone(room.Usernames), func(username string) bool {
				return username == c.myUsername()
			})
			info.Name = ptr.Ptr(strings.Join(others, ", "))
		} else {
			info.Type = ptr.Ptr(database.RoomTypeDM)
			for _, uid := range room.UIDs {
				if uid != c.myID() {
					members.OtherUserID = networkid.UserID(uid)
				}
			}
		}
		return info, nil
	}

	info.Type = ptr.Ptr(database.RoomTypeDefault)
	info.Name = ptr.Ptr(room.DisplayName())
	info.Topic = ptr.Ptr(room.Topic)
	info.Avatar = c.avatar("/avatar/room/"+url.PathEscape(room.ID), room.AvatarETag)
	users, total, err := c.API.Members(ctx, room, maxMembers)
	if err != nil {
		return nil, err
	}
	members.TotalMemberCount = total
	members.IsFull = len(users) >= total
	for _, user := range users {
		c.rememberUser(user.ID, user.Username)
		members.MemberMap.Set(bridgev2.ChatMember{
			EventSender: c.sender(user.ID),
			Membership:  event.MembershipJoin,
			UserInfo:    c.userInfo(&user),
		})
	}
	return info, nil
}

func (c *RocketClient) GetUserInfo(ctx context.Context, ghost *bridgev2.Ghost) (*bridgev2.UserInfo, error) {
	user, err := c.API.UserInfo(ctx, string(ghost.ID), "")
	if err != nil {
		return nil, err
	}
	c.rememberUser(user.ID, user.Username)
	return c.userInfo(user), nil
}

func (c *RocketClient) userInfo(user *rocketchat.User) *bridgev2.UserInfo {
	username := user.Username
	return &bridgev2.UserInfo{
		Identifiers: []string{"rocketchat:" + username},
		Name:        ptr.Ptr(c.Main.Config.FormatDisplayname(user.Name, username)),
		Avatar:      c.avatar("/avatar/"+url.PathEscape(username), user.AvatarETag),
		IsBot:       ptr.Ptr(user.Type == "bot" || user.Type == "app"),
		ExtraUpdates: func(ctx context.Context, ghost *bridgev2.Ghost) bool {
			meta := ghost.Metadata.(*GhostMetadata)
			changed := meta.Username != username
			meta.Username = username
			return changed
		},
	}
}

// avatar returns the avatar behind an /avatar link. Without an etag there is
// no uploaded avatar and Rocket.Chat would serve generated initials.
func (c *RocketClient) avatar(path, etag string) *bridgev2.Avatar {
	if etag == "" {
		return &bridgev2.Avatar{Remove: true}
	}
	return &bridgev2.Avatar{
		ID: networkid.AvatarID(path + "?etag=" + etag),
		Get: func(ctx context.Context) ([]byte, error) {
			data, _, err := c.API.Download(ctx, path+"?etag="+url.QueryEscape(etag))
			return data, err
		},
	}
}
