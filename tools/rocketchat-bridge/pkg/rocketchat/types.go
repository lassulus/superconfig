package rocketchat

import (
	"bytes"
	"encoding/json"
	"fmt"
	"time"
)

// Time is a Rocket.Chat timestamp: an ISO 8601 string in REST responses and
// EJSON `{"$date": <unix ms>}` on the realtime API.
type Time struct {
	time.Time
}

func (t *Time) UnmarshalJSON(data []byte) error {
	data = bytes.TrimSpace(data)
	switch {
	case bytes.Equal(data, []byte("null")):
		t.Time = time.Time{}
		return nil
	case len(data) > 0 && data[0] == '{':
		var ejson struct {
			Date json.RawMessage `json:"$date"`
		}
		if err := json.Unmarshal(data, &ejson); err != nil {
			return err
		}
		var ms int64
		if err := json.Unmarshal(ejson.Date, &ms); err == nil {
			t.Time = time.UnixMilli(ms)
			return nil
		}
		return t.UnmarshalJSON(ejson.Date)
	default:
		var str string
		if err := json.Unmarshal(data, &str); err != nil {
			return fmt.Errorf("unexpected timestamp %s", data)
		}
		parsed, err := time.Parse(time.RFC3339Nano, str)
		if err != nil {
			return err
		}
		t.Time = parsed
		return nil
	}
}

func (t Time) MarshalJSON() ([]byte, error) {
	if t.IsZero() {
		return []byte("null"), nil
	}
	return json.Marshal(t.UTC().Format(time.RFC3339Nano))
}

type UserRef struct {
	ID       string `json:"_id"`
	Username string `json:"username"`
	Name     string `json:"name,omitempty"`
}

type User struct {
	ID         string `json:"_id"`
	Username   string `json:"username"`
	Name       string `json:"name"`
	Type       string `json:"type"`
	Active     bool   `json:"active"`
	AvatarETag string `json:"avatarETag"`
}

type Mention struct {
	ID       string `json:"_id"`
	Username string `json:"username"`
	Name     string `json:"name"`
	Type     string `json:"type"`
}

type Reaction struct {
	Usernames []string `json:"usernames"`
}

type FileProp struct {
	ID   string `json:"_id"`
	Name string `json:"name"`
	Type string `json:"type"`
	Size int64  `json:"size"`
}

type Dimensions struct {
	Width  int `json:"width"`
	Height int `json:"height"`
}

type Attachment struct {
	Type        string `json:"type"`
	Title       string `json:"title"`
	TitleLink   string `json:"title_link"`
	Description string `json:"description"`
	Text        string `json:"text"`
	FileID      string `json:"fileId"`

	ImageURL        string      `json:"image_url"`
	ImageType       string      `json:"image_type"`
	ImageSize       int64       `json:"image_size"`
	ImageDimensions *Dimensions `json:"image_dimensions"`
	AudioURL        string      `json:"audio_url"`
	AudioType       string      `json:"audio_type"`
	AudioSize       int64       `json:"audio_size"`
	VideoURL        string      `json:"video_url"`
	VideoType       string      `json:"video_type"`
	VideoSize       int64       `json:"video_size"`

	// set on quotes (replies outside threads)
	MessageLink string `json:"message_link"`
	AuthorName  string `json:"author_name"`

	Encryption json.RawMessage `json:"encryption"`
}

type Message struct {
	ID          string              `json:"_id"`
	RoomID      string              `json:"rid"`
	Msg         string              `json:"msg"`
	TS          Time                `json:"ts"`
	User        UserRef             `json:"u"`
	UpdatedAt   Time                `json:"_updatedAt"`
	EditedAt    *Time               `json:"editedAt"`
	Type        string              `json:"t"`
	ThreadID    string              `json:"tmid"`
	Mentions    []Mention           `json:"mentions"`
	MD          []Node              `json:"md"`
	Attachments []Attachment        `json:"attachments"`
	Files       []FileProp          `json:"files"`
	File        *FileProp           `json:"file"`
	Reactions   map[string]Reaction `json:"reactions"`
	Alias       string              `json:"alias"`
}

const (
	RoomTypeChannel = "c"
	RoomTypePrivate = "p"
	RoomTypeDirect  = "d"
)

type Room struct {
	ID          string   `json:"_id"`
	Type        string   `json:"t"`
	Name        string   `json:"name"`
	FName       string   `json:"fname"`
	Topic       string   `json:"topic"`
	Usernames   []string `json:"usernames"`
	UIDs        []string `json:"uids"`
	AvatarETag  string   `json:"avatarETag"`
	UsersCount  int      `json:"usersCount"`
	LastMessage *Message `json:"lastMessage"`
	LM          Time     `json:"lm"`
	ReadOnly    bool     `json:"ro"`
	Archived    bool     `json:"archived"`
	Encrypted   bool     `json:"encrypted"`
}

// DisplayName is the name Rocket.Chat shows for channels and groups.
func (r *Room) DisplayName() string {
	if r.FName != "" {
		return r.FName
	}
	return r.Name
}

type Subscription struct {
	ID                   string `json:"_id"`
	RoomID               string `json:"rid"`
	Type                 string `json:"t"`
	Name                 string `json:"name"`
	FName                string `json:"fname"`
	LastSeen             Time   `json:"ls"`
	Unread               int    `json:"unread"`
	Alert                bool   `json:"alert"`
	Open                 bool   `json:"open"`
	Favorite             bool   `json:"f"`
	DisableNotifications bool   `json:"disableNotifications"`
}

// Node is a node of the abstract syntax tree Rocket.Chat's message parser
// stores in Message.MD. Value is a list of nodes, a single node, a string or
// an object depending on the type.
type Node struct {
	Type      string          `json:"type"`
	Value     json.RawMessage `json:"value"`
	Language  string          `json:"language"`
	Level     int             `json:"level"`
	Number    *int            `json:"number"`
	Status    bool            `json:"status"`
	ShortCode string          `json:"shortCode"`
	Unicode   string          `json:"unicode"`
}
