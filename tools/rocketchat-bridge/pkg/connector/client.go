package connector

import (
	"context"
	"errors"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/simplevent"
	"maunium.net/go/mautrix/bridgev2/status"

	"rocketchat-bridge/pkg/rocketchat"
)

func (rc *RocketConnector) LoadUserLogin(ctx context.Context, login *bridgev2.UserLogin) error {
	meta := login.Metadata.(*UserLoginMetadata)
	api, err := rocketchat.NewClient(meta.Server, string(login.ID), meta.Token)
	if err != nil {
		return err
	}
	c := &RocketClient{
		Main:      rc,
		UserLogin: login,
		API:       api,
		rooms:     make(map[string]*roomState),
		usernames: make(map[string]string),
	}
	c.loggedIn.Store(meta.Token != "")
	login.Client = c
	return nil
}

// RocketClient is the connection of one Rocket.Chat account.
type RocketClient struct {
	Main      *RocketConnector
	UserLogin *bridgev2.UserLogin
	API       *rocketchat.Client

	loggedIn atomic.Bool
	stop     atomic.Pointer[context.CancelFunc]
	rt       atomic.Pointer[rocketchat.Realtime]

	mu sync.Mutex
	// rooms the user is in, from rooms.get and later updates
	rooms map[string]*roomState
	// username -> user ID of every user seen, reactions and typing only
	// name users by username
	usernames map[string]string
}

type roomState struct {
	room     rocketchat.Room
	lastSeen time.Time
}

var _ bridgev2.NetworkAPI = (*RocketClient)(nil)

func (c *RocketClient) myID() string {
	return string(c.UserLogin.ID)
}

func (c *RocketClient) myUsername() string {
	return c.UserLogin.RemoteProfile.Username
}

func (c *RocketClient) Connect(ctx context.Context) {
	if !c.loggedIn.Load() {
		c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateBadCredentials, Error: "rc-not-logged-in"})
		return
	}
	ctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	if old := c.stop.Swap(&cancel); old != nil {
		(*old)()
	}
	go c.run(ctx)
}

func (c *RocketClient) Disconnect() {
	if stop := c.stop.Swap(nil); stop != nil {
		(*stop)()
	}
	if rt := c.rt.Swap(nil); rt != nil {
		rt.Close()
	}
}

func (c *RocketClient) IsLoggedIn() bool {
	return c.loggedIn.Load()
}

func (c *RocketClient) LogoutRemote(ctx context.Context) {
	c.Disconnect()
	if err := c.API.Logout(ctx); err != nil {
		zerolog.Ctx(ctx).Err(err).Msg("Failed to log out of Rocket.Chat")
	}
	c.loggedIn.Store(false)
}

func (c *RocketClient) IsThisUser(ctx context.Context, userID networkid.UserID) bool {
	return string(userID) == c.myID()
}

// run keeps the realtime connection up until ctx is cancelled.
func (c *RocketClient) run(ctx context.Context) {
	log := c.UserLogin.Log.With().Str("action", "rocketchat connection").Logger()
	ctx = log.WithContext(ctx)
	backoff := 5 * time.Second
	for {
		c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateConnecting})
		start := time.Now()
		err := c.connectOnce(ctx)
		if ctx.Err() != nil {
			return
		}
		if errors.Is(err, rocketchat.ErrUnauthorized) {
			log.Err(err).Msg("Rocket.Chat rejected the login token")
			c.loggedIn.Store(false)
			c.UserLogin.BridgeState.Send(status.BridgeState{
				StateEvent: status.StateBadCredentials,
				Error:      "rc-token-rejected",
				Message:    "Rocket.Chat rejected the login, log in again",
			})
			return
		}
		if time.Since(start) > 5*time.Minute {
			backoff = 5 * time.Second
		}
		log.Err(err).Dur("retry_in", backoff).Msg("Rocket.Chat connection lost")
		c.UserLogin.BridgeState.Send(status.BridgeState{
			StateEvent: status.StateTransientDisconnect,
			Error:      "rc-connection-lost",
			Message:    err.Error(),
		})
		select {
		case <-time.After(backoff):
		case <-ctx.Done():
			return
		}
		backoff = min(backoff*2, 5*time.Minute)
	}
}

func (c *RocketClient) connectOnce(ctx context.Context) error {
	me, err := c.API.Me(ctx)
	if err != nil {
		return err
	}
	if me.Username != c.UserLogin.RemoteName || me.Name != c.UserLogin.RemoteProfile.Name {
		c.UserLogin.RemoteName = me.Username
		c.UserLogin.RemoteProfile.Username = me.Username
		c.UserLogin.RemoteProfile.Name = me.Name
		if err = c.UserLogin.Save(ctx); err != nil {
			zerolog.Ctx(ctx).Err(err).Msg("Failed to save updated profile")
		}
	}
	rt, err := c.API.Connect(ctx, func(evt rocketchat.StreamEvent) {
		c.handleStreamEvent(ctx, evt)
	})
	if err != nil {
		return err
	}
	c.rt.Store(rt)
	defer func() {
		c.rt.CompareAndSwap(rt, nil)
		rt.Close()
	}()
	subs := [][2]string{
		{"stream-room-messages", "__my_messages__"},
		{"stream-notify-user", c.myID() + "/subscriptions-changed"},
		{"stream-notify-user", c.myID() + "/rooms-changed"},
	}
	for _, sub := range subs {
		if err = rt.Subscribe(ctx, sub[0], sub[1]); err != nil {
			return err
		}
	}
	if err = c.syncRooms(ctx, rt); err != nil {
		return err
	}
	c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateConnected})
	select {
	case <-rt.Done():
		return rt.Err()
	case <-ctx.Done():
		return ctx.Err()
	}
}

func subscribeRoom(ctx context.Context, rt *rocketchat.Realtime, roomID string) error {
	for _, evt := range []string{"deleteMessage", "deleteMessageBulk", "user-activity"} {
		if err := rt.Subscribe(ctx, "stream-notify-room", roomID+"/"+evt); err != nil {
			return err
		}
	}
	return nil
}

// syncRooms fetches all rooms of the user and resyncs their portals, which
// creates missing ones and backfills what was missed while disconnected.
func (c *RocketClient) syncRooms(ctx context.Context, rt *rocketchat.Realtime) error {
	rooms, err := c.API.Rooms(ctx)
	if err != nil {
		return err
	}
	subs, err := c.API.Subscriptions(ctx)
	if err != nil {
		return err
	}
	lastSeen := make(map[string]time.Time, len(subs))
	for _, sub := range subs {
		lastSeen[sub.RoomID] = sub.LastSeen.Time
	}
	for _, room := range rooms {
		if _, ok := lastSeen[room.ID]; !ok {
			// only rooms with a subscription are ones the user is in
			continue
		}
		c.mu.Lock()
		c.rooms[room.ID] = &roomState{room: room, lastSeen: lastSeen[room.ID]}
		c.mu.Unlock()
		if err = subscribeRoom(ctx, rt, room.ID); err != nil {
			return err
		}
		c.queueResync(&room)
	}
	return nil
}

func roomLatestTS(room *rocketchat.Room) time.Time {
	if room.LastMessage != nil {
		return room.LastMessage.TS.Time
	}
	return room.LM.Time
}

func (c *RocketClient) queueResync(room *rocketchat.Room) {
	c.UserLogin.QueueRemoteEvent(&simplevent.ChatResync{
		EventMeta:       c.eventMeta(bridgev2.RemoteEventChatResync, room.ID),
		GetChatInfoFunc: c.GetChatInfo,
		LatestMessageTS: roomLatestTS(room),
	})
}

func (c *RocketClient) eventMeta(evtType bridgev2.RemoteEventType, roomID string) simplevent.EventMeta {
	return simplevent.EventMeta{
		Type:         evtType,
		PortalKey:    c.portalKey(roomID),
		CreatePortal: evtType == bridgev2.RemoteEventChatResync || evtType == bridgev2.RemoteEventMessageUpsert,
		LogContext: func(lc zerolog.Context) zerolog.Context {
			return lc.Str("room_id", roomID)
		},
	}
}

// room returns the cached room, fetching it if the user just joined.
func (c *RocketClient) room(ctx context.Context, roomID string) (*rocketchat.Room, error) {
	c.mu.Lock()
	state := c.rooms[roomID]
	c.mu.Unlock()
	if state != nil {
		return &state.room, nil
	}
	room, err := c.API.RoomInfo(ctx, roomID)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.rooms[roomID] = &roomState{room: *room}
	c.mu.Unlock()
	if rt := c.rt.Load(); rt != nil {
		if err = subscribeRoom(ctx, rt, roomID); err != nil {
			zerolog.Ctx(ctx).Err(err).Str("room_id", roomID).Msg("Failed to subscribe to room events")
		}
	}
	return room, nil
}

func (c *RocketClient) rememberUser(id, username string) {
	if id == "" || username == "" {
		return
	}
	c.mu.Lock()
	c.usernames[username] = id
	c.mu.Unlock()
}

// userIDByUsername resolves a username, from the cache if possible since
// users.info is rate limited.
func (c *RocketClient) userIDByUsername(ctx context.Context, username string) (string, error) {
	if username == c.myUsername() {
		return c.myID(), nil
	}
	c.mu.Lock()
	id := c.usernames[username]
	c.mu.Unlock()
	if id != "" {
		return id, nil
	}
	user, err := c.API.UserInfo(ctx, "", username)
	if err != nil {
		return "", err
	}
	c.rememberUser(user.ID, user.Username)
	return user.ID, nil
}

func (c *RocketClient) portalKey(roomID string) networkid.PortalKey {
	return networkid.PortalKey{ID: networkid.PortalID(roomID), Receiver: c.UserLogin.ID}
}

func (c *RocketClient) sender(userID string) bridgev2.EventSender {
	sender := bridgev2.EventSender{
		IsFromMe: userID == c.myID(),
		Sender:   networkid.UserID(userID),
	}
	if sender.IsFromMe {
		sender.SenderLogin = c.UserLogin.ID
	}
	return sender
}

func splitEventName(name string) (string, string) {
	idx := strings.LastIndexByte(name, '/')
	if idx < 0 {
		return "", name
	}
	return name[:idx], name[idx+1:]
}
