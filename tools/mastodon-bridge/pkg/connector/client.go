package connector

import (
	"cmp"
	"context"
	"encoding/json"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mattn/go-mastodon"
	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/simplevent"
	"maunium.net/go/mautrix/bridgev2/status"

	"mastodon-bridge/pkg/api"
)

func (mc *MastodonConnector) LoadUserLogin(ctx context.Context, login *bridgev2.UserLogin) error {
	meta := login.Metadata.(*UserLoginMetadata)
	c := &MastodonClient{
		Main:      mc,
		UserLogin: login,
		API:       api.New(meta.Server, meta.ClientID, meta.ClientSecret, meta.Token),
		sent:      make(map[mastodon.ID]sentStatus),
	}
	c.loggedIn.Store(meta.Token != "")
	login.Client = c
	return nil
}

// MastodonClient is the connection of one Mastodon account.
type MastodonClient struct {
	Main      *MastodonConnector
	UserLogin *bridgev2.UserLogin
	API       *api.Client

	loggedIn atomic.Bool
	stop     atomic.Pointer[context.CancelFunc]

	instance          atomic.Pointer[api.Instance]
	defaultVisibility atomic.Value

	// held while a status is posted: its echo on the stream waits for the
	// ID, then goes to the room it was written in
	postMu sync.Mutex
	sent   map[mastodon.ID]sentStatus
}

type sentStatus struct {
	portal networkid.PortalKey
	txn    networkid.TransactionID
}

var _ bridgev2.NetworkAPI = (*MastodonClient)(nil)

func (c *MastodonClient) meta() *UserLoginMetadata {
	return c.UserLogin.Metadata.(*UserLoginMetadata)
}

func (c *MastodonClient) myHandle() string {
	return string(c.UserLogin.ID)
}

func (c *MastodonClient) handleOf(acct *mastodon.Account) string {
	return handle(acct.Acct, c.meta().Domain)
}

func (c *MastodonClient) Connect(ctx context.Context) {
	if !c.loggedIn.Load() {
		c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateBadCredentials, Error: "mastodon-not-logged-in"})
		return
	}
	ctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	if old := c.stop.Swap(&cancel); old != nil {
		(*old)()
	}
	go c.run(ctx)
}

func (c *MastodonClient) Disconnect() {
	if stop := c.stop.Swap(nil); stop != nil {
		(*stop)()
	}
}

func (c *MastodonClient) IsLoggedIn() bool {
	return c.loggedIn.Load()
}

func (c *MastodonClient) LogoutRemote(ctx context.Context) {
	c.Disconnect()
	if err := c.API.RevokeToken(ctx); err != nil {
		zerolog.Ctx(ctx).Err(err).Msg("Failed to revoke the Mastodon token")
	}
	c.loggedIn.Store(false)
}

func (c *MastodonClient) IsThisUser(ctx context.Context, userID networkid.UserID) bool {
	return string(userID) == c.myHandle()
}

// run keeps the stream up until ctx is cancelled or the token is revoked.
func (c *MastodonClient) run(ctx context.Context) {
	log := c.UserLogin.Log.With().Str("action", "mastodon connection").Logger()
	ctx = log.WithContext(ctx)
	backoff := 5 * time.Second
	for {
		c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateConnecting})
		start := time.Now()
		err := c.connectOnce(ctx)
		if ctx.Err() != nil {
			return
		}
		if api.IsUnauthorized(err) {
			log.Err(err).Msg("Mastodon rejected the token")
			c.loggedIn.Store(false)
			c.UserLogin.BridgeState.Send(status.BridgeState{
				StateEvent: status.StateBadCredentials,
				Error:      "mastodon-token-rejected",
				Message:    "Mastodon rejected the login (revoked?), log in again",
			})
			return
		}
		if time.Since(start) > 5*time.Minute {
			backoff = 5 * time.Second
		}
		log.Err(err).Dur("retry_in", backoff).Msg("Mastodon connection lost")
		c.UserLogin.BridgeState.Send(status.BridgeState{
			StateEvent: status.StateTransientDisconnect,
			Error:      "mastodon-connection-lost",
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

type streamEvent struct {
	name string
	data []byte
}

func (c *MastodonClient) connectOnce(ctx context.Context) error {
	me, err := c.API.GetAccountCurrentUser(ctx)
	if err != nil {
		return err
	}
	instance, err := c.API.Instance(ctx)
	if err != nil {
		return err
	}
	c.instance.Store(instance)
	if me.Source != nil && me.Source.Privacy != nil {
		c.defaultVisibility.Store(*me.Source.Privacy)
	}
	if c.UserLogin.RemoteProfile.Name != me.DisplayName {
		c.UserLogin.RemoteProfile.Name = me.DisplayName
		if err = c.UserLogin.Save(ctx); err != nil {
			zerolog.Ctx(ctx).Err(err).Msg("Failed to save updated profile")
		}
	}
	for _, id := range []networkid.PortalID{portalTimeline, portalPosts, portalNotifications} {
		c.UserLogin.QueueRemoteEvent(&simplevent.ChatResync{
			EventMeta: simplevent.EventMeta{
				Type:         bridgev2.RemoteEventChatResync,
				PortalKey:    c.portalKey(id),
				CreatePortal: true,
			},
			GetChatInfoFunc: c.GetChatInfo,
		})
	}

	// the stream is subscribed before catching up, so nothing falls in
	// between; its events wait until the catch-up is through
	streamCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	events := make(chan streamEvent, 256)
	streamErr := make(chan error, 1)
	ready := make(chan struct{})
	base := cmp.Or(instance.Configuration.URLs.Streaming, c.meta().Server)
	go func() {
		streamErr <- c.API.Stream(streamCtx, base, func() { close(ready) }, func(name string, data []byte) {
			select {
			case events <- streamEvent{name, data}:
			case <-streamCtx.Done():
			}
		})
	}()
	select {
	case <-ready:
	case err = <-streamErr:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
	if err = c.catchUp(ctx); err != nil {
		return err
	}
	c.UserLogin.BridgeState.Send(status.BridgeState{StateEvent: status.StateConnected})
	for {
		select {
		case evt := <-events:
			c.handleStreamEvent(ctx, evt)
		case err = <-streamErr:
			for {
				select {
				case evt := <-events:
					c.handleStreamEvent(ctx, evt)
				default:
					return err
				}
			}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (c *MastodonClient) handleStreamEvent(ctx context.Context, evt streamEvent) {
	log := zerolog.Ctx(ctx).With().Str("stream_event", evt.name).Logger()
	ctx = log.WithContext(ctx)
	var err error
	switch evt.name {
	case "update", "status.update":
		var st api.Status
		if err = json.Unmarshal(evt.data, &st); err == nil {
			if evt.name == "status.update" {
				c.handleEdit(ctx, &st)
			} else {
				c.routeStatus(ctx, &st)
				c.advance(&c.meta().HomeSince, st.ID)
			}
		}
	case "notification":
		var n api.Notification
		if err = json.Unmarshal(evt.data, &n); err == nil {
			c.handleNotification(ctx, &n)
			c.advance(&c.meta().NotifSince, n.ID)
		}
	case "delete":
		c.handleDelete(ctx, mastodon.ID(evt.data))
		return
	default:
		return
	}
	if err != nil {
		log.Err(err).Msg("Failed to parse stream event")
		return
	}
	if err = c.UserLogin.Save(ctx); err != nil {
		log.Err(err).Msg("Failed to save stream position")
	}
}

func (c *MastodonClient) advance(cursor *string, id mastodon.ID) {
	if *cursor == "" || id.Compare(mastodon.ID(*cursor)) > 0 {
		*cursor = string(id)
	}
}

// catchUp bridges what happened while the bridge was away, oldest first:
// the home feed and the notifications after the last ones bridged. Direct
// messages come with them (the user's own and those of followed accounts in
// the home feed, every other one as a mention).
func (c *MastodonClient) catchUp(ctx context.Context) error {
	meta := c.meta()
	if !meta.Synced {
		return c.initialSync(ctx)
	}
	type item struct {
		id     mastodon.ID
		at     time.Time
		handle func()
	}
	var items []item
	const pages = 20
	cursor := mastodon.ID(meta.HomeSince)
	for range pages {
		statuses, err := c.API.HomeTimeline(ctx, cursor, "", 40)
		if err != nil {
			return err
		} else if len(statuses) == 0 {
			break
		}
		for _, st := range statuses {
			items = append(items, item{st.ID, st.CreatedAt, func() { c.routeStatus(ctx, st) }})
		}
		cursor = maxID(statuses[0].ID, statuses[len(statuses)-1].ID)
	}
	meta.HomeSince = string(cursor)
	cursor = mastodon.ID(meta.NotifSince)
	for range pages {
		notifications, err := c.API.Notifications(ctx, cursor, "", 40)
		if err != nil {
			return err
		} else if len(notifications) == 0 {
			break
		}
		for _, n := range notifications {
			items = append(items, item{n.ID, n.CreatedAt, func() { c.handleNotification(ctx, n) }})
		}
		cursor = maxID(notifications[0].ID, notifications[len(notifications)-1].ID)
	}
	meta.NotifSince = string(cursor)
	slices.SortStableFunc(items, func(a, b item) int { return a.at.Compare(b.at) })
	for _, it := range items {
		it.handle()
	}
	zerolog.Ctx(ctx).Info().Int("events", len(items)).Msg("Caught up")
	return c.UserLogin.Save(ctx)
}

func maxID(a, b mastodon.ID) mastodon.ID {
	if a.Compare(b) > 0 {
		return a
	}
	return b
}

// initialSync fills the rooms after the first login: the recent home feed,
// the user's recent posts and the direct conversations with their threads.
func (c *MastodonClient) initialSync(ctx context.Context) error {
	meta := c.meta()
	seen := map[mastodon.ID]*api.Status{}
	add := func(statuses ...*api.Status) {
		for _, st := range statuses {
			seen[st.ID] = st
		}
	}
	home, err := c.API.HomeTimeline(ctx, "", "", 40)
	if err != nil {
		return err
	}
	if len(home) > 0 {
		meta.HomeSince = string(home[0].ID)
		more, err := c.API.HomeTimeline(ctx, "", home[len(home)-1].ID, 10)
		if err != nil {
			return err
		}
		home = append(home, more...)
	}
	add(home...)
	own, err := c.API.AccountStatuses(ctx, mastodon.ID(meta.AccountID), 20)
	if err != nil {
		return err
	}
	add(own...)
	conversations, err := c.API.Conversations(ctx, 20)
	if err != nil {
		return err
	}
	for _, conv := range conversations {
		if conv.LastStatus == nil {
			continue
		}
		thread, err := c.API.Thread(ctx, conv.LastStatus)
		if err != nil {
			return err
		}
		for _, st := range thread {
			if st.Visibility == mastodon.VisibilityDirectMessage {
				add(st)
			}
		}
	}
	notifications, err := c.API.Notifications(ctx, "", "", 1)
	if err != nil {
		return err
	}
	if len(notifications) > 0 {
		meta.NotifSince = string(notifications[0].ID)
	}
	statuses := make([]*api.Status, 0, len(seen))
	for _, st := range seen {
		statuses = append(statuses, st)
	}
	slices.SortFunc(statuses, func(a, b *api.Status) int { return a.ID.Compare(b.ID) })
	for _, st := range statuses {
		c.routeStatus(ctx, st)
	}
	meta.Synced = true
	zerolog.Ctx(ctx).Info().Int("statuses", len(statuses)).Msg("Initial sync done")
	return c.UserLogin.Save(ctx)
}

func (c *MastodonClient) portalKey(id networkid.PortalID) networkid.PortalKey {
	return networkid.PortalKey{ID: id, Receiver: c.UserLogin.ID}
}

func (c *MastodonClient) sender(h string) bridgev2.EventSender {
	sender := bridgev2.EventSender{
		IsFromMe: h == c.myHandle(),
		Sender:   networkid.UserID(h),
	}
	if sender.IsFromMe {
		sender.SenderLogin = c.UserLogin.ID
	}
	return sender
}
