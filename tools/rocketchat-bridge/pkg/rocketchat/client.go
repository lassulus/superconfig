// Package rocketchat is a small client for the Rocket.Chat REST API and its
// DDP realtime API, covering what the bridge needs.
package rocketchat

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"net/url"
	"strconv"
	"strings"
	"time"
)

var ErrUnauthorized = errors.New("unauthorized")

type APIError struct {
	StatusCode int
	ErrorType  string          `json:"errorType"`
	Message    string          `json:"error"`
	Details    json.RawMessage `json:"details"`
}

func (e *APIError) Error() string {
	if e.ErrorType != "" && e.ErrorType != e.Message {
		return fmt.Sprintf("HTTP %d: %s (%s)", e.StatusCode, e.Message, e.ErrorType)
	}
	return fmt.Sprintf("HTTP %d: %s", e.StatusCode, e.Message)
}

func (e *APIError) Unwrap() error {
	if e.StatusCode == http.StatusUnauthorized {
		return ErrUnauthorized
	}
	return nil
}

type Client struct {
	Server *url.URL
	UserID string
	Token  string
	HTTP   *http.Client
}

func NewClient(server, userID, token string) (*Client, error) {
	parsed, err := ParseServer(server)
	if err != nil {
		return nil, err
	}
	return &Client{
		Server: parsed,
		UserID: userID,
		Token:  token,
		HTTP:   &http.Client{Timeout: 2 * time.Minute},
	}, nil
}

// ParseServer normalizes the server address the user typed in.
func ParseServer(server string) (*url.URL, error) {
	server = strings.TrimSpace(server)
	if !strings.Contains(server, "://") {
		server = "https://" + server
	}
	parsed, err := url.Parse(server)
	if err != nil {
		return nil, err
	} else if parsed.Scheme != "https" && parsed.Scheme != "http" || parsed.Host == "" {
		return nil, fmt.Errorf("invalid server address %q", server)
	}
	parsed.Path = strings.TrimSuffix(parsed.Path, "/")
	parsed.RawQuery, parsed.Fragment = "", ""
	return parsed, nil
}

// URL resolves a path or URL from the API (file and avatar links are relative)
// against the server.
func (c *Client) URL(ref string) (*url.URL, error) {
	parsed, err := url.Parse(ref)
	if err != nil {
		return nil, err
	}
	if !parsed.IsAbs() {
		parsed.Path = c.Server.Path + "/" + strings.TrimPrefix(parsed.Path, "/")
		parsed = c.Server.ResolveReference(parsed)
	}
	return parsed, nil
}

func (c *Client) newRequest(ctx context.Context, method string, target *url.URL, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, target.String(), body)
	if err != nil {
		return nil, err
	}
	// only hand the token to our own server, not to links in messages
	if target.Host == c.Server.Host && c.Token != "" {
		req.Header.Set("X-User-Id", c.UserID)
		req.Header.Set("X-Auth-Token", c.Token)
	}
	return req, nil
}

// Rocket.Chat rate limits every REST route per IP, by default to 10 calls a
// minute; calls that hit the limit wait for the reset this many times.
const rateLimitRetries = 3

func (c *Client) call(ctx context.Context, method, endpoint string, query url.Values, body, out any) error {
	target, err := c.URL("/api/v1/" + endpoint)
	if err != nil {
		return err
	}
	target.RawQuery = query.Encode()
	var reqBody []byte
	contentType := ""
	switch typed := body.(type) {
	case nil:
	case *multipartBody:
		reqBody = typed.data
		contentType = typed.contentType
	default:
		if reqBody, err = json.Marshal(body); err != nil {
			return err
		}
		contentType = "application/json"
	}
	for attempt := 0; ; attempt++ {
		var bodyReader io.Reader
		if reqBody != nil {
			bodyReader = bytes.NewReader(reqBody)
		}
		req, err := c.newRequest(ctx, method, target, bodyReader)
		if err != nil {
			return err
		}
		if contentType != "" {
			req.Header.Set("Content-Type", contentType)
		}
		req.Header.Set("Accept", "application/json")
		resp, err := c.HTTP.Do(req)
		if err != nil {
			return err
		}
		data, err := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if err != nil {
			return err
		}
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			if out != nil {
				if err = json.Unmarshal(data, out); err != nil {
					return fmt.Errorf("failed to parse %s response: %w", endpoint, err)
				}
			}
			return nil
		}
		apiErr := parseError(resp.StatusCode, data)
		if apiErr.ErrorType != "error-too-many-requests" && resp.StatusCode != http.StatusTooManyRequests || attempt >= rateLimitRetries {
			return apiErr
		}
		wait := time.Minute
		if reset, err := strconv.ParseInt(resp.Header.Get("X-RateLimit-Reset"), 10, 64); err == nil {
			wait = min(max(time.Until(time.UnixMilli(reset)), time.Second), 2*time.Minute)
		}
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func parseError(status int, data []byte) *APIError {
	apiErr := &APIError{StatusCode: status}
	if json.Unmarshal(data, apiErr) != nil || apiErr.Message == "" {
		var alt struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(data, &alt)
		apiErr.Message = alt.Message
		if apiErr.Message == "" {
			apiErr.Message = http.StatusText(status)
		}
	}
	return apiErr
}

type LoginResult struct {
	UserID    string `json:"userId"`
	AuthToken string `json:"authToken"`
	Me        User   `json:"me"`
}

// Login logs in with a password. code is the TOTP or email code for accounts
// with two-factor authentication; without it such accounts fail with an
// APIError whose ErrorType is "totp-required".
func Login(ctx context.Context, server, user, password, code string) (*Client, *LoginResult, error) {
	c, err := NewClient(server, "", "")
	if err != nil {
		return nil, nil, err
	}
	body := map[string]string{"user": user, "password": password}
	if code != "" {
		body["code"] = code
	}
	var resp struct {
		Data LoginResult `json:"data"`
	}
	if err = c.call(ctx, http.MethodPost, "login", nil, body, &resp); err != nil {
		var apiErr *APIError
		if errors.As(err, &apiErr) && apiErr.ErrorType == "" {
			// login returns the Meteor error code in "error"
			apiErr.ErrorType = apiErr.Message
		}
		return nil, nil, err
	}
	c.UserID, c.Token = resp.Data.UserID, resp.Data.AuthToken
	return c, &resp.Data, nil
}

func (c *Client) Logout(ctx context.Context) error {
	return c.call(ctx, http.MethodPost, "logout", nil, nil, nil)
}

func (c *Client) Me(ctx context.Context) (*User, error) {
	var me User
	return &me, c.call(ctx, http.MethodGet, "me", nil, nil, &me)
}

func (c *Client) UserInfo(ctx context.Context, userID, username string) (*User, error) {
	query := url.Values{}
	if userID != "" {
		query.Set("userId", userID)
	} else {
		query.Set("username", username)
	}
	var resp struct {
		User User `json:"user"`
	}
	return &resp.User, c.call(ctx, http.MethodGet, "users.info", query, nil, &resp)
}

func (c *Client) Subscriptions(ctx context.Context) ([]Subscription, error) {
	var resp struct {
		Update []Subscription `json:"update"`
	}
	err := c.call(ctx, http.MethodGet, "subscriptions.get", nil, nil, &resp)
	return resp.Update, err
}

func (c *Client) Rooms(ctx context.Context) ([]Room, error) {
	var resp struct {
		Update []Room `json:"update"`
	}
	err := c.call(ctx, http.MethodGet, "rooms.get", nil, nil, &resp)
	return resp.Update, err
}

func (c *Client) RoomInfo(ctx context.Context, roomID string) (*Room, error) {
	var resp struct {
		Room Room `json:"room"`
	}
	return &resp.Room, c.call(ctx, http.MethodGet, "rooms.info", url.Values{"roomId": {roomID}}, nil, &resp)
}

// Channels lists all public channels of the server.
func (c *Client) Channels(ctx context.Context) ([]Room, error) {
	var channels []Room
	for {
		var resp struct {
			Channels []Room `json:"channels"`
			Total    int    `json:"total"`
		}
		query := url.Values{"offset": {strconv.Itoa(len(channels))}, "count": {"100"}}
		if err := c.call(ctx, http.MethodGet, "channels.list", query, nil, &resp); err != nil {
			return nil, err
		}
		channels = append(channels, resp.Channels...)
		if len(resp.Channels) == 0 || len(channels) >= resp.Total {
			return channels, nil
		}
	}
}

// JoinChannel joins the public channel with the given name.
func (c *Client) JoinChannel(ctx context.Context, name string) error {
	return c.call(ctx, http.MethodPost, "channels.join", nil, map[string]string{"roomName": name}, nil)
}

func typePrefix(roomType string) string {
	switch roomType {
	case RoomTypeChannel:
		return "channels"
	case RoomTypePrivate:
		return "groups"
	default:
		return "im"
	}
}

// Members returns up to count members of a room and the total member count.
func (c *Client) Members(ctx context.Context, room *Room, count int) ([]User, int, error) {
	var resp struct {
		Members []User `json:"members"`
		Total   int    `json:"total"`
	}
	query := url.Values{"roomId": {room.ID}, "count": {strconv.Itoa(count)}}
	err := c.call(ctx, http.MethodGet, typePrefix(room.Type)+".members", query, nil, &resp)
	return resp.Members, resp.Total, err
}

// History returns up to count messages between oldest and latest (both
// exclusive, zero means unbounded), newest first, thread replies included.
func (c *Client) History(ctx context.Context, room *Room, oldest, latest time.Time, count int) ([]Message, error) {
	query := url.Values{
		"roomId":             {room.ID},
		"count":              {strconv.Itoa(count)},
		"showThreadMessages": {"true"},
	}
	if !oldest.IsZero() {
		query.Set("oldest", oldest.UTC().Format(time.RFC3339Nano))
	}
	if !latest.IsZero() {
		query.Set("latest", latest.UTC().Format(time.RFC3339Nano))
	}
	var resp struct {
		Messages []Message `json:"messages"`
	}
	err := c.call(ctx, http.MethodGet, typePrefix(room.Type)+".history", query, nil, &resp)
	return resp.Messages, err
}

// NewMessageID generates an ID in the format Rocket.Chat uses (Meteor's
// Random.id), so a message can be recognized when it comes back on the
// realtime API before chat.sendMessage returned.
func NewMessageID() string {
	const alphabet = "23456789ABCDEFGHJKLMNPQRSTWXYZabcdefghijkmnopqrstuvwxyz"
	buf := make([]byte, 17)
	_, _ = rand.Read(buf)
	for i, b := range buf {
		buf[i] = alphabet[int(b)%len(alphabet)]
	}
	return string(buf)
}

type OutgoingMessage struct {
	ID       string `json:"_id,omitempty"`
	RoomID   string `json:"rid"`
	Msg      string `json:"msg"`
	ThreadID string `json:"tmid,omitempty"`
}

func (c *Client) SendMessage(ctx context.Context, msg *OutgoingMessage) (*Message, error) {
	var resp struct {
		Message Message `json:"message"`
	}
	return &resp.Message, c.call(ctx, http.MethodPost, "chat.sendMessage", nil, map[string]any{"message": msg}, &resp)
}

func (c *Client) GetMessage(ctx context.Context, messageID string) (*Message, error) {
	var resp struct {
		Message Message `json:"message"`
	}
	err := c.call(ctx, http.MethodGet, "chat.getMessage", url.Values{"msgId": {messageID}}, nil, &resp)
	return &resp.Message, err
}

func (c *Client) UpdateMessage(ctx context.Context, roomID, messageID, text string) (*Message, error) {
	var resp struct {
		Message Message `json:"message"`
	}
	err := c.call(ctx, http.MethodPost, "chat.update", nil, map[string]string{
		"roomId": roomID,
		"msgId":  messageID,
		"text":   text,
	}, &resp)
	return &resp.Message, err
}

func (c *Client) DeleteMessage(ctx context.Context, roomID, messageID string) error {
	return c.call(ctx, http.MethodPost, "chat.delete", nil, map[string]string{
		"roomId": roomID,
		"msgId":  messageID,
	}, nil)
}

func (c *Client) React(ctx context.Context, messageID, shortcode string, shouldReact bool) error {
	return c.call(ctx, http.MethodPost, "chat.react", nil, map[string]any{
		"messageId":   messageID,
		"emoji":       shortcode,
		"shouldReact": shouldReact,
	}, nil)
}

func (c *Client) MarkRead(ctx context.Context, roomID string) error {
	return c.call(ctx, http.MethodPost, "subscriptions.read", nil, map[string]string{"rid": roomID}, nil)
}

type multipartBody struct {
	data        []byte
	contentType string
}

// UploadFile uploads a file to a room without posting it yet, see SendFile.
func (c *Client) UploadFile(ctx context.Context, roomID, fileName, mimeType string, data []byte) (string, error) {
	var buf bytes.Buffer
	writer := multipart.NewWriter(&buf)
	header := textproto.MIMEHeader{}
	header.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename=%q`, fileName))
	header.Set("Content-Type", mimeType)
	part, err := writer.CreatePart(header)
	if err != nil {
		return "", err
	}
	if _, err = part.Write(data); err != nil {
		return "", err
	}
	if err = writer.Close(); err != nil {
		return "", err
	}
	var resp struct {
		File struct {
			ID string `json:"_id"`
		} `json:"file"`
	}
	body := &multipartBody{data: buf.Bytes(), contentType: writer.FormDataContentType()}
	err = c.call(ctx, http.MethodPost, "rooms.media/"+url.PathEscape(roomID), nil, body, &resp)
	return resp.File.ID, err
}

// SendFile posts a file uploaded with UploadFile as a message.
func (c *Client) SendFile(ctx context.Context, roomID, fileID, caption, threadID string) (*Message, error) {
	body := map[string]string{"msg": caption}
	if threadID != "" {
		body["tmid"] = threadID
	}
	var resp struct {
		Message Message `json:"message"`
	}
	endpoint := fmt.Sprintf("rooms.mediaConfirm/%s/%s", url.PathEscape(roomID), url.PathEscape(fileID))
	return &resp.Message, c.call(ctx, http.MethodPost, endpoint, nil, body, &resp)
}

// Download fetches a file or avatar link from the API.
func (c *Client) Download(ctx context.Context, ref string) ([]byte, string, error) {
	target, err := c.URL(ref)
	if err != nil {
		return nil, "", err
	}
	req, err := c.newRequest(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, "", err
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("HTTP %s fetching %s", resp.Status, target.Path)
	}
	data, err := io.ReadAll(resp.Body)
	return data, resp.Header.Get("Content-Type"), err
}
