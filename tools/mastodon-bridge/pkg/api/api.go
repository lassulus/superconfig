// Package api adds what github.com/mattn/go-mastodon lacks to its client:
// statuses with quotes, /api/v2/instance, media uploads with a file name and
// type, an Idempotency-Key header, waiting out rate limits and a streaming
// connection whose end the caller sees.
package api

import (
	"bytes"
	"context"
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

	"github.com/mattn/go-mastodon"
)

// Scopes are the OAuth scopes the bridge uses, nothing more.
const Scopes = "read:accounts read:statuses read:notifications read:search write:statuses write:media write:favourites write:follows"

// RedirectURI is the out-of-band redirect: Mastodon shows the code to copy.
const RedirectURI = "urn:ietf:wg:oauth:2.0:oob"

type Client struct {
	*mastodon.Client
}

var httpClient = http.Client{Transport: &transport{base: &http.Transport{
	Proxy:                 http.ProxyFromEnvironment,
	ResponseHeaderTimeout: time.Minute,
	IdleConnTimeout:       90 * time.Second,
}}}

func New(server, clientID, clientSecret, token string) *Client {
	c := mastodon.NewClient(&mastodon.Config{
		Server:       server,
		ClientID:     clientID,
		ClientSecret: clientSecret,
		AccessToken:  token,
	})
	c.Client = httpClient
	c.UserAgent = "mastodon-bridge"
	return &Client{c}
}

// RegisterApp registers the bridge as an OAuth application on server.
func RegisterApp(ctx context.Context, server string) (*mastodon.Application, error) {
	return mastodon.RegisterApp(ctx, &mastodon.AppConfig{
		Client:       httpClient,
		Server:       server,
		ClientName:   "Matrix bridge",
		RedirectURIs: RedirectURI,
		Scopes:       Scopes,
	})
}

// IsUnauthorized tells whether the server refused the token.
func IsUnauthorized(err error) bool {
	var apiErr *mastodon.APIError
	return errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusUnauthorized
}

type idempotencyKey struct{}

// WithIdempotencyKey makes requests with ctx carry the Idempotency-Key
// header, so a repeated POST /api/v1/statuses doesn't post twice.
func WithIdempotencyKey(ctx context.Context, key string) context.Context {
	return context.WithValue(ctx, idempotencyKey{}, key)
}

type transport struct {
	base http.RoundTripper
}

// RoundTrip adds the idempotency key and waits out 429 responses until the
// time the server names, then repeats the request.
func (t *transport) RoundTrip(req *http.Request) (*http.Response, error) {
	if key, ok := req.Context().Value(idempotencyKey{}).(string); ok {
		req = req.Clone(req.Context())
		req.Header.Set("Idempotency-Key", key)
	}
	for {
		resp, err := t.base.RoundTrip(req)
		if err != nil || resp.StatusCode != http.StatusTooManyRequests {
			return resp, err
		}
		if req.Body != nil && req.GetBody == nil {
			return resp, nil
		}
		wait := RetryAfter(resp.Header, time.Now())
		_ = resp.Body.Close()
		select {
		case <-time.After(wait):
		case <-req.Context().Done():
			return nil, req.Context().Err()
		}
		if req.GetBody != nil {
			req = req.Clone(req.Context())
			if req.Body, err = req.GetBody(); err != nil {
				return nil, err
			}
		}
	}
}

// RetryAfter is how long to wait after a 429: until X-RateLimit-Reset,
// else Retry-After, else a minute; at least a second, at most an hour.
func RetryAfter(header http.Header, now time.Time) time.Duration {
	wait := time.Minute
	if reset, err := time.Parse(time.RFC3339Nano, header.Get("X-RateLimit-Reset")); err == nil {
		wait = reset.Sub(now)
	} else if secs, err := strconv.Atoi(header.Get("Retry-After")); err == nil {
		wait = time.Duration(secs) * time.Second
	}
	return min(max(wait, time.Second), time.Hour)
}

// Status is mastodon.Status with the quote of Mastodon 4.5+.
type Status struct {
	mastodon.Status
	Reblog *Status `json:"reblog"`
	Quote  *Quote  `json:"quote"`
}

type Quote struct {
	State        string           `json:"state"`
	QuotedStatus *mastodon.Status `json:"quoted_status"`
}

type Notification struct {
	ID        mastodon.ID      `json:"id"`
	Type      string           `json:"type"`
	CreatedAt time.Time        `json:"created_at"`
	Account   mastodon.Account `json:"account"`
	Status    *Status          `json:"status"`
}

type Conversation struct {
	ID         mastodon.ID `json:"id"`
	LastStatus *Status     `json:"last_status"`
}

// Instance is the part of /api/v2/instance the bridge uses.
type Instance struct {
	Domain        string `json:"domain"`
	Configuration struct {
		URLs struct {
			Streaming string `json:"streaming"`
		} `json:"urls"`
		Statuses struct {
			MaxCharacters            int `json:"max_characters"`
			MaxMediaAttachments      int `json:"max_media_attachments"`
			CharactersReservedPerURL int `json:"characters_reserved_per_url"`
		} `json:"statuses"`
		MediaAttachments struct {
			SupportedMIMETypes []string `json:"supported_mime_types"`
			ImageSizeLimit     int64    `json:"image_size_limit"`
			VideoSizeLimit     int64    `json:"video_size_limit"`
			DescriptionLimit   int      `json:"description_limit"`
		} `json:"media_attachments"`
	} `json:"configuration"`
}

func (c *Client) do(ctx context.Context, method, path string, query url.Values, body io.Reader, contentType string, out any) (int, error) {
	u, err := url.Parse(c.Config.Server)
	if err != nil {
		return 0, err
	}
	u = u.JoinPath(path)
	u.RawQuery = query.Encode()
	req, err := http.NewRequestWithContext(ctx, method, u.String(), body)
	if err != nil {
		return 0, err
	}
	req.Header.Set("Authorization", "Bearer "+c.Config.AccessToken)
	req.Header.Set("User-Agent", c.UserAgent)
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := c.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.NewDecoder(resp.Body).Decode(&e)
		return resp.StatusCode, &mastodon.APIError{StatusCode: resp.StatusCode, Message: e.Error}
	}
	if out == nil {
		return resp.StatusCode, nil
	}
	return resp.StatusCode, json.NewDecoder(resp.Body).Decode(out)
}

func (c *Client) get(ctx context.Context, path string, query url.Values, out any) error {
	_, err := c.do(ctx, http.MethodGet, path, query, nil, "", out)
	return err
}

func page(minID, maxID mastodon.ID, limit int) url.Values {
	q := url.Values{"limit": {strconv.Itoa(limit)}}
	if minID != "" {
		q.Set("min_id", string(minID))
	}
	if maxID != "" {
		q.Set("max_id", string(maxID))
	}
	return q
}

// HomeTimeline returns home feed statuses, newest first. With minID it is
// the page right after minID.
func (c *Client) HomeTimeline(ctx context.Context, minID, maxID mastodon.ID, limit int) (out []*Status, err error) {
	return out, c.get(ctx, "/api/v1/timelines/home", page(minID, maxID, limit), &out)
}

func (c *Client) Notifications(ctx context.Context, minID, maxID mastodon.ID, limit int) (out []*Notification, err error) {
	return out, c.get(ctx, "/api/v1/notifications", page(minID, maxID, limit), &out)
}

func (c *Client) AccountStatuses(ctx context.Context, accountID mastodon.ID, limit int) (out []*Status, err error) {
	return out, c.get(ctx, "/api/v1/accounts/"+url.PathEscape(string(accountID))+"/statuses", page("", "", limit), &out)
}

func (c *Client) Conversations(ctx context.Context, limit int) (out []*Conversation, err error) {
	return out, c.get(ctx, "/api/v1/conversations", page("", "", limit), &out)
}

func (c *Client) Status(ctx context.Context, id mastodon.ID) (out *Status, err error) {
	return out, c.get(ctx, "/api/v1/statuses/"+url.PathEscape(string(id)), nil, &out)
}

// Thread returns the ancestors, the status itself and its descendants.
func (c *Client) Thread(ctx context.Context, status *Status) ([]*Status, error) {
	var out struct {
		Ancestors   []*Status `json:"ancestors"`
		Descendants []*Status `json:"descendants"`
	}
	err := c.get(ctx, "/api/v1/statuses/"+url.PathEscape(string(status.ID))+"/context", nil, &out)
	return append(append(out.Ancestors, status), out.Descendants...), err
}

func (c *Client) Instance(ctx context.Context) (out *Instance, err error) {
	return out, c.get(ctx, "/api/v2/instance", nil, &out)
}

// UploadMedia uploads a file and waits until Mastodon has processed it, as
// a status can only use processed media.
func (c *Client) UploadMedia(ctx context.Context, data []byte, fileName, mimeType, description string) (mastodon.ID, error) {
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	header := textproto.MIMEHeader{}
	header.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename=%q`, fileName))
	header.Set("Content-Type", mimeType)
	part, err := mw.CreatePart(header)
	if err != nil {
		return "", err
	}
	_, _ = part.Write(data)
	if description != "" {
		_ = mw.WriteField("description", description)
	}
	if err = mw.Close(); err != nil {
		return "", err
	}
	var att mastodon.Attachment
	code, err := c.do(ctx, http.MethodPost, "/api/v2/media", nil, &body, mw.FormDataContentType(), &att)
	for delay := time.Second; err == nil && code != http.StatusOK; delay = min(delay*2, 10*time.Second) {
		select {
		case <-time.After(delay):
		case <-ctx.Done():
			return "", ctx.Err()
		}
		// 206 while processing, 200 when done
		code, err = c.do(ctx, http.MethodGet, "/api/v1/media/"+url.PathEscape(string(att.ID)), nil, nil, "", nil)
	}
	return att.ID, err
}

// Stream reads the user stream (home feed and notifications) until it
// fails, calling handle for every event. It returns once ready was called
// after the server accepted the subscription, so events from then on reach
// handle. A connection that stays silent for longer than the server's
// heartbeats is ended.
func (c *Client) Stream(ctx context.Context, base string, ready func(), handle func(event string, data []byte)) error {
	u, err := url.Parse(base)
	if err != nil {
		return err
	}
	switch u.Scheme {
	case "wss":
		u.Scheme = "https"
	case "ws":
		u.Scheme = "http"
	}
	u = u.JoinPath("/api/v1/streaming/user")
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.Config.AccessToken)
	req.Header.Set("User-Agent", c.UserAgent)
	req.Header.Set("Accept", "text/event-stream")
	resp, err := c.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return &mastodon.APIError{StatusCode: resp.StatusCode, Message: "streaming"}
	}
	ready()
	const silence = 2 * time.Minute
	watchdog := time.AfterFunc(silence, cancel)
	defer watchdog.Stop()
	return readSSE(resp.Body, func() { watchdog.Reset(silence) }, handle)
}

func readSSE(r io.Reader, alive func(), handle func(event string, data []byte)) error {
	buf := make([]byte, 0, 64*1024)
	var name string
	var data []byte
	var pending []byte
	for {
		n, err := r.Read(buf[:cap(buf)])
		if n > 0 {
			alive()
			pending = append(pending, buf[:n]...)
			for {
				idx := bytes.IndexByte(pending, '\n')
				if idx < 0 {
					break
				}
				line := strings.TrimSuffix(string(pending[:idx]), "\r")
				pending = pending[idx+1:]
				switch {
				case line == "":
					if name != "" || len(data) > 0 {
						handle(name, data)
					}
					name, data = "", nil
				case strings.HasPrefix(line, ":"):
					// heartbeat
				case strings.HasPrefix(line, "event:"):
					name = strings.TrimSpace(line[len("event:"):])
				case strings.HasPrefix(line, "data:"):
					if len(data) > 0 {
						data = append(data, '\n')
					}
					data = append(data, strings.TrimPrefix(line[len("data:"):], " ")...)
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return io.ErrUnexpectedEOF
			}
			return err
		}
	}
}
