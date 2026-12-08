package rocketchat

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

// StreamEvent is an event from a DDP stream subscription, e.g. collection
// "stream-room-messages" with Args [message].
type StreamEvent struct {
	Collection string
	EventName  string
	Args       []json.RawMessage
}

type ddpMessage struct {
	Msg        string          `json:"msg"`
	ID         string          `json:"id,omitempty"`
	Method     string          `json:"method,omitempty"`
	Name       string          `json:"name,omitempty"`
	Params     []any           `json:"params,omitempty"`
	Version    string          `json:"version,omitempty"`
	Support    []string        `json:"support,omitempty"`
	Collection string          `json:"collection,omitempty"`
	Fields     *ddpFields      `json:"fields,omitempty"`
	Result     json.RawMessage `json:"result,omitempty"`
	Error      *ddpError       `json:"error,omitempty"`
	Subs       []string        `json:"subs,omitempty"`
}

type ddpFields struct {
	EventName string            `json:"eventName"`
	Args      []json.RawMessage `json:"args"`
}

type ddpError struct {
	Error   any    `json:"error"`
	Reason  string `json:"reason"`
	Message string `json:"message"`
}

type callResult struct {
	result json.RawMessage
	err    error
}

// Realtime is a connection to the DDP websocket API. Each connection lives
// until its context is cancelled or the socket breaks; reconnecting means
// creating a new one.
type Realtime struct {
	client  *Client
	conn    *websocket.Conn
	handler func(StreamEvent)

	nextID    atomic.Uint64
	pending   map[string]chan callResult
	pendingMu sync.Mutex
	writeMu   sync.Mutex
	done      chan struct{}
	err       error
}

// Connect opens the websocket, logs in with the client's token and starts
// delivering stream events to handler, sequentially in a single goroutine.
func (c *Client) Connect(ctx context.Context, handler func(StreamEvent)) (*Realtime, error) {
	target, err := c.URL("/websocket")
	if err != nil {
		return nil, err
	}
	if target.Scheme == "https" {
		target.Scheme = "wss"
	} else {
		target.Scheme = "ws"
	}
	conn, _, err := websocket.Dial(ctx, target.String(), &websocket.DialOptions{HTTPClient: c.HTTP})
	if err != nil {
		return nil, err
	}
	// messages contain whole chat messages, lift the 32 KiB default
	conn.SetReadLimit(64 << 20)
	rt := &Realtime{
		client:  c,
		conn:    conn,
		handler: handler,
		pending: make(map[string]chan callResult),
		done:    make(chan struct{}),
	}
	if err = rt.handshake(ctx); err != nil {
		_ = conn.CloseNow()
		return nil, err
	}
	go rt.readLoop(context.WithoutCancel(ctx))
	if _, err = rt.Call(ctx, "login", map[string]string{"resume": c.Token}); err != nil {
		rt.Close()
		var ddpErr *DDPError
		if errors.As(err, &ddpErr) && ddpErr.Code == "403" {
			return nil, fmt.Errorf("%w: %w", ErrUnauthorized, err)
		}
		return nil, fmt.Errorf("realtime login failed: %w", err)
	}
	return rt, nil
}

func (rt *Realtime) handshake(ctx context.Context) error {
	if err := rt.send(ctx, &ddpMessage{Msg: "connect", Version: "1", Support: []string{"1"}}); err != nil {
		return err
	}
	for {
		var msg ddpMessage
		if err := rt.read(ctx, &msg); err != nil {
			return err
		}
		switch msg.Msg {
		case "connected":
			return nil
		case "failed":
			return fmt.Errorf("server refused DDP version")
		}
	}
}

func (rt *Realtime) send(ctx context.Context, msg any) error {
	data, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	rt.writeMu.Lock()
	defer rt.writeMu.Unlock()
	return rt.conn.Write(ctx, websocket.MessageText, data)
}

func (rt *Realtime) read(ctx context.Context, into *ddpMessage) error {
	_, data, err := rt.conn.Read(ctx)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, into)
}

func (rt *Realtime) readLoop(ctx context.Context) {
	// events go through a queue so a slow handler can't stall pings and
	// method results
	events := make(chan StreamEvent, 1024)
	go func() {
		for evt := range events {
			rt.handler(evt)
		}
	}()
	defer close(events)
	defer rt.shutdown()
	// ping regularly so a dead connection shows up as a read timeout
	go func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				_ = rt.send(ctx, &ddpMessage{Msg: "ping"})
			case <-rt.done:
				return
			}
		}
	}()
	for {
		var msg ddpMessage
		readCtx, cancel := context.WithTimeout(ctx, 90*time.Second)
		_, data, err := rt.conn.Read(readCtx)
		cancel()
		if err != nil {
			rt.err = err
			return
		}
		if err = json.Unmarshal(data, &msg); err != nil {
			continue
		}
		switch msg.Msg {
		case "ping":
			go func() { _ = rt.send(ctx, &ddpMessage{Msg: "pong", ID: msg.ID}) }()
		case "result":
			rt.pendingMu.Lock()
			ch := rt.pending[msg.ID]
			delete(rt.pending, msg.ID)
			rt.pendingMu.Unlock()
			if ch != nil {
				var res callResult
				if msg.Error != nil {
					res.err = newDDPError(msg.Error)
				} else {
					res.result = msg.Result
				}
				ch <- res
			}
		case "ready":
			rt.resolveSubs(msg.Subs, nil)
		case "nosub":
			var err error = &DDPError{Message: "subscription refused"}
			if msg.Error != nil {
				err = newDDPError(msg.Error)
			}
			rt.resolveSubs([]string{msg.ID}, err)
		case "changed", "added":
			if msg.Fields != nil {
				events <- StreamEvent{Collection: msg.Collection, EventName: msg.Fields.EventName, Args: msg.Fields.Args}
			}
		}
	}
}

func (rt *Realtime) resolveSubs(ids []string, err error) {
	rt.pendingMu.Lock()
	defer rt.pendingMu.Unlock()
	for _, id := range ids {
		if ch := rt.pending[id]; ch != nil {
			delete(rt.pending, id)
			ch <- callResult{err: err}
		}
	}
}

func (rt *Realtime) shutdown() {
	rt.pendingMu.Lock()
	for id, ch := range rt.pending {
		delete(rt.pending, id)
		ch <- callResult{err: errors.New("connection closed")}
	}
	rt.pendingMu.Unlock()
	_ = rt.conn.CloseNow()
	close(rt.done)
}

// Done is closed when the connection is gone, Err then says why.
func (rt *Realtime) Done() <-chan struct{} {
	return rt.done
}

func (rt *Realtime) Err() error {
	return rt.err
}

func (rt *Realtime) Close() {
	_ = rt.conn.Close(websocket.StatusNormalClosure, "")
}

func (rt *Realtime) request(ctx context.Context, msg *ddpMessage) (json.RawMessage, error) {
	msg.ID = strconv.FormatUint(rt.nextID.Add(1), 10)
	ch := make(chan callResult, 1)
	rt.pendingMu.Lock()
	rt.pending[msg.ID] = ch
	rt.pendingMu.Unlock()
	if err := rt.send(ctx, msg); err != nil {
		rt.pendingMu.Lock()
		delete(rt.pending, msg.ID)
		rt.pendingMu.Unlock()
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	select {
	case res := <-ch:
		return res.result, res.err
	case <-ctx.Done():
		rt.pendingMu.Lock()
		delete(rt.pending, msg.ID)
		rt.pendingMu.Unlock()
		return nil, ctx.Err()
	}
}

// Call calls a DDP method.
func (rt *Realtime) Call(ctx context.Context, method string, params ...any) (json.RawMessage, error) {
	return rt.request(ctx, &ddpMessage{Msg: "method", Method: method, Params: params})
}

// Subscribe subscribes to a stream (e.g. "stream-notify-room") event and
// waits until the server accepted it.
func (rt *Realtime) Subscribe(ctx context.Context, stream, eventName string) error {
	_, err := rt.request(ctx, &ddpMessage{Msg: "sub", Name: stream, Params: []any{eventName, false}})
	return err
}

type DDPError struct {
	Code    string
	Message string
}

func (e *DDPError) Error() string {
	if e.Code == "" {
		return e.Message
	}
	return fmt.Sprintf("%s (%s)", e.Message, e.Code)
}

func newDDPError(e *ddpError) *DDPError {
	msg := e.Reason
	if msg == "" {
		msg = e.Message
	}
	return &DDPError{Code: fmt.Sprint(e.Error), Message: msg}
}
