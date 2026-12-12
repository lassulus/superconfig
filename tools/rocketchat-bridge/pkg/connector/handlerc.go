package connector

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/simplevent"
	"maunium.net/go/mautrix/event"

	"rocketchat-bridge/pkg/emoji"
	"rocketchat-bridge/pkg/rocketchat"
)

func (c *RocketClient) handleStreamEvent(ctx context.Context, evt rocketchat.StreamEvent) {
	log := zerolog.Ctx(ctx).With().Str("collection", evt.Collection).Str("event_name", evt.EventName).Logger()
	ctx = log.WithContext(ctx)
	var err error
	switch evt.Collection {
	case "stream-room-messages":
		// __my_messages__ also carries messages of public rooms the user can
		// read but is not in; the server marks those in the second argument
		var room struct {
			RoomParticipant bool `json:"roomParticipant"`
		}
		if unmarshalArg(evt.Args, 1, &room) == nil && !room.RoomParticipant {
			break
		}
		var msg rocketchat.Message
		if err = unmarshalArg(evt.Args, 0, &msg); err == nil {
			c.handleMessage(ctx, &msg)
		}
	case "stream-notify-room":
		roomID, name := splitEventName(evt.EventName)
		switch name {
		case "deleteMessage":
			var deleted struct {
				ID string `json:"_id"`
			}
			if err = unmarshalArg(evt.Args, 0, &deleted); err == nil {
				c.queueRemove(ctx, roomID, deleted.ID)
			}
		case "deleteMessageBulk":
			var bulk struct {
				IDs []string `json:"ids"`
			}
			if err = unmarshalArg(evt.Args, 0, &bulk); err == nil {
				// pruning by time range without ids isn't bridged
				for _, id := range bulk.IDs {
					c.queueRemove(ctx, roomID, id)
				}
			}
		case "user-activity":
			c.handleActivity(ctx, roomID, evt.Args)
		}
	case "stream-notify-user":
		_, name := splitEventName(evt.EventName)
		var action string
		if err = unmarshalArg(evt.Args, 0, &action); err != nil {
			break
		}
		switch name {
		case "subscriptions-changed":
			var sub rocketchat.Subscription
			if err = unmarshalArg(evt.Args, 1, &sub); err == nil {
				c.handleSubscriptionChange(ctx, action, &sub)
			}
		case "rooms-changed":
			var room rocketchat.Room
			if err = unmarshalArg(evt.Args, 1, &room); err == nil {
				c.handleRoomChange(ctx, action, &room)
			}
		}
	}
	if err != nil {
		log.Err(err).Msg("Failed to parse realtime event")
	}
}

func unmarshalArg(args []json.RawMessage, idx int, into any) error {
	if idx >= len(args) {
		return fmt.Errorf("missing argument %d", idx)
	}
	return json.Unmarshal(args[idx], into)
}

// txnID is what identifies a message we sent ourselves when it comes back:
// text messages get their ID from us, file messages only get one from
// Rocket.Chat after the upload.
func txnID(msg *rocketchat.Message) networkid.TransactionID {
	if len(msg.Files) > 0 {
		return networkid.TransactionID("file:" + msg.Files[0].ID)
	}
	return networkid.TransactionID(msg.ID)
}

func (c *RocketClient) handleMessage(ctx context.Context, msg *rocketchat.Message) {
	c.rememberUser(msg.User.ID, msg.User.Username)
	if _, err := c.room(ctx, msg.RoomID); err != nil {
		zerolog.Ctx(ctx).Err(err).Str("room_id", msg.RoomID).Msg("Failed to get room of message")
		return
	}
	switch msg.Type {
	case "":
		c.queueMessage(msg)
	case "uj", "ujt", "ul", "ult", "au", "ru":
		c.handleMembership(ctx, msg)
	case "r", "room_changed_topic", "room_changed_avatar":
		c.refreshRoom(ctx, msg.RoomID)
	case "rm":
		// deleted message placeholder (Message_ShowDeletedStatus)
		c.queueRemove(ctx, msg.RoomID, msg.ID)
	default:
		if renderSystemMessage(msg) != "" {
			c.queueMessage(msg)
		}
	}
}

func (c *RocketClient) queueMessage(msg *rocketchat.Message) {
	meta := c.eventMeta(bridgev2.RemoteEventMessageUpsert, msg.RoomID)
	meta.Sender = c.sender(msg.User.ID)
	meta.Timestamp = msg.TS.Time
	meta.StreamOrder = msg.TS.UnixMilli()
	meta.LogContext = func(lc zerolog.Context) zerolog.Context {
		return lc.Str("room_id", msg.RoomID).Str("message_id", msg.ID).Str("sender_id", msg.User.ID)
	}
	c.UserLogin.QueueRemoteEvent(&simplevent.Message[*rocketchat.Message]{
		EventMeta:          meta,
		Data:               msg,
		ID:                 networkid.MessageID(msg.ID),
		TransactionID:      txnID(msg),
		ConvertMessageFunc: c.convertMessage,
		HandleExistingFunc: c.handleExisting,
	})
}

// handleExisting gets every later version of a bridged message: edits,
// reaction changes, thread counters. Only edits and reactions are bridged.
func (c *RocketClient) handleExisting(
	ctx context.Context, portal *bridgev2.Portal, intent bridgev2.MatrixAPI, existing []*database.Message, msg *rocketchat.Message,
) (bridgev2.UpsertResult, error) {
	var res bridgev2.UpsertResult
	meta := existing[0].Metadata.(*MessageMetadata)
	if msg.EditedAt != nil && msg.EditedAt.UnixMilli() > meta.EditedAt {
		meta.EditedAt = msg.EditedAt.UnixMilli()
		res.SaveParts = true
		evtMeta := c.eventMeta(bridgev2.RemoteEventEdit, msg.RoomID)
		evtMeta.Sender = c.sender(msg.User.ID)
		evtMeta.Timestamp = msg.EditedAt.Time
		res.SubEvents = append(res.SubEvents, &simplevent.Message[*rocketchat.Message]{
			EventMeta:       evtMeta,
			Data:            msg,
			ID:              networkid.MessageID(msg.ID),
			TargetMessage:   networkid.MessageID(msg.ID),
			ConvertEditFunc: c.convertEdit,
		})
	}
	if hasReactions := len(msg.Reactions) > 0; hasReactions || meta.HasReactions {
		if hasReactions != meta.HasReactions {
			meta.HasReactions = hasReactions
			res.SaveParts = true
		}
		res.SubEvents = append(res.SubEvents, &simplevent.ReactionSync{
			EventMeta:     c.eventMeta(bridgev2.RemoteEventReactionSync, msg.RoomID),
			TargetMessage: networkid.MessageID(msg.ID),
			Reactions:     c.reactionSync(ctx, msg),
		})
	}
	return res, nil
}

func (c *RocketClient) reactionSync(ctx context.Context, msg *rocketchat.Message) *bridgev2.ReactionSyncData {
	data := &bridgev2.ReactionSyncData{
		Users:       map[networkid.UserID]*bridgev2.ReactionSyncUser{},
		HasAllUsers: true,
	}
	for _, reaction := range c.reactions(ctx, msg) {
		user := data.Users[reaction.Sender.Sender]
		if user == nil {
			user = &bridgev2.ReactionSyncUser{HasAllReactions: true}
			data.Users[reaction.Sender.Sender] = user
		}
		user.Reactions = append(user.Reactions, reaction)
	}
	return data
}

// reactions converts the reactions of a message, keyed by shortcode with the
// usernames of who reacted.
func (c *RocketClient) reactions(ctx context.Context, msg *rocketchat.Message) []*bridgev2.BackfillReaction {
	var out []*bridgev2.BackfillReaction
	for shortcode, reaction := range msg.Reactions {
		emojiText := emoji.Unicode(shortcode)
		if emojiText == "" {
			// custom emoji
			emojiText = shortcode
		}
		for _, username := range reaction.Usernames {
			userID, err := c.userIDByUsername(ctx, username)
			if err != nil {
				zerolog.Ctx(ctx).Err(err).Str("username", username).Msg("Failed to resolve reacting user")
				continue
			}
			out = append(out, &bridgev2.BackfillReaction{
				Sender:  c.sender(userID),
				EmojiID: networkid.EmojiID(shortcode),
				Emoji:   emojiText,
			})
		}
	}
	return out
}

// queueRemove bridges a deletion. The deleting user isn't known, so the
// redaction comes from the author.
func (c *RocketClient) queueRemove(ctx context.Context, roomID, messageID string) {
	part, err := c.Main.Bridge.DB.Message.GetFirstPartByID(ctx, c.UserLogin.ID, networkid.MessageID(messageID))
	if err != nil {
		zerolog.Ctx(ctx).Err(err).Str("message_id", messageID).Msg("Failed to look up deleted message")
		return
	} else if part == nil {
		return
	}
	meta := c.eventMeta(bridgev2.RemoteEventMessageRemove, roomID)
	meta.Sender = c.sender(string(part.SenderID))
	c.UserLogin.QueueRemoteEvent(&simplevent.MessageRemove{
		EventMeta:     meta,
		TargetMessage: networkid.MessageID(messageID),
	})
}

func (c *RocketClient) handleActivity(ctx context.Context, roomID string, args []json.RawMessage) {
	var username string
	var activities []string
	if unmarshalArg(args, 0, &username) != nil || unmarshalArg(args, 1, &activities) != nil || username == c.myUsername() {
		return
	}
	userID, err := c.userIDByUsername(ctx, username)
	if err != nil {
		zerolog.Ctx(ctx).Err(err).Str("username", username).Msg("Failed to resolve typing user")
		return
	}
	typing := &simplevent.Typing{EventMeta: c.eventMeta(bridgev2.RemoteEventTyping, roomID)}
	typing.Sender = c.sender(userID)
	for _, activity := range activities {
		typing.Timeout = 15 * time.Second
		switch activity {
		case "user-uploading":
			typing.Type = bridgev2.TypingTypeUploadingMedia
		case "user-recording":
			typing.Type = bridgev2.TypingTypeRecordingMedia
		}
	}
	c.UserLogin.QueueRemoteEvent(typing)
}

func (c *RocketClient) handleMembership(ctx context.Context, msg *rocketchat.Message) {
	// joins and leaves are about the sender, adds and removes name the
	// target user in msg
	member := bridgev2.ChatMember{EventSender: c.sender(msg.User.ID), Membership: event.MembershipJoin}
	switch msg.Type {
	case "ul", "ult":
		member.Membership = event.MembershipLeave
	case "au", "ru":
		userID, err := c.userIDByUsername(ctx, msg.Msg)
		if err != nil {
			zerolog.Ctx(ctx).Err(err).Str("username", msg.Msg).Msg("Failed to resolve member")
			return
		}
		member.EventSender = c.sender(userID)
		member.MemberSender = c.sender(msg.User.ID)
		if msg.Type == "ru" {
			member.Membership = event.MembershipLeave
		}
	}
	evtMeta := c.eventMeta(bridgev2.RemoteEventChatInfoChange, msg.RoomID)
	evtMeta.Sender = c.sender(msg.User.ID)
	evtMeta.Timestamp = msg.TS.Time
	c.UserLogin.QueueRemoteEvent(&simplevent.ChatInfoChange{
		EventMeta: evtMeta,
		ChatInfoChange: &bridgev2.ChatInfoChange{MemberChanges: &bridgev2.ChatMemberList{
			MemberMap: bridgev2.ChatMemberMap{}.Set(member),
		}},
	})
}

// refreshRoom refetches a room after Rocket.Chat announced changes to it.
func (c *RocketClient) refreshRoom(ctx context.Context, roomID string) {
	room, err := c.API.RoomInfo(ctx, roomID)
	if err != nil {
		zerolog.Ctx(ctx).Err(err).Str("room_id", roomID).Msg("Failed to refresh room")
		return
	}
	c.updateRoom(room)
	c.queueResync(room)
}

func (c *RocketClient) updateRoom(room *rocketchat.Room) {
	c.mu.Lock()
	if state := c.rooms[room.ID]; state != nil {
		state.room = *room
	} else {
		c.rooms[room.ID] = &roomState{room: *room}
	}
	c.mu.Unlock()
}

func (c *RocketClient) handleRoomChange(ctx context.Context, action string, room *rocketchat.Room) {
	if action != "updated" && action != "inserted" {
		return
	}
	c.mu.Lock()
	state := c.rooms[room.ID]
	c.mu.Unlock()
	// rooms-changed fires on every message (lastMessage), only renames,
	// topic and avatar changes matter
	if state != nil && state.room.Name == room.Name && state.room.FName == room.FName &&
		state.room.Topic == room.Topic && state.room.AvatarETag == room.AvatarETag {
		return
	}
	c.refreshRoom(ctx, room.ID)
}

func (c *RocketClient) handleSubscriptionChange(ctx context.Context, action string, sub *rocketchat.Subscription) {
	switch action {
	case "inserted":
		// joined or added to a room
		c.refreshRoom(ctx, sub.RoomID)
	case "removed":
		c.mu.Lock()
		delete(c.rooms, sub.RoomID)
		c.mu.Unlock()
		evtMeta := c.eventMeta(bridgev2.RemoteEventChatDelete, sub.RoomID)
		evtMeta.Sender = c.sender(c.myID())
		c.UserLogin.QueueRemoteEvent(&simplevent.ChatDelete{EventMeta: evtMeta, OnlyForMe: true})
	case "updated":
		// read on another client
		c.mu.Lock()
		state := c.rooms[sub.RoomID]
		advanced := state != nil && sub.LastSeen.After(state.lastSeen)
		if advanced {
			state.lastSeen = sub.LastSeen.Time
		}
		c.mu.Unlock()
		if advanced {
			evtMeta := c.eventMeta(bridgev2.RemoteEventReadReceipt, sub.RoomID)
			evtMeta.Sender = c.sender(c.myID())
			c.UserLogin.QueueRemoteEvent(&simplevent.Receipt{EventMeta: evtMeta, ReadUpTo: sub.LastSeen.Time})
		}
	}
}
