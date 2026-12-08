// Package emoji maps between Rocket.Chat emoji shortcodes and unicode emoji.
// Reactions on Rocket.Chat are always shortcodes (`:joy:`), Matrix reactions
// are the emoji themselves.
package emoji

import (
	_ "embed"
	"encoding/json"
	"regexp"
	"strings"
	"sync"
)

//go:generate go run generate.go
//go:embed emoji.json
var data []byte

var load = sync.OnceValue(func() (maps struct {
	ToUnicode   map[string]string `json:"to_unicode"`
	ToShortcode map[string]string `json:"to_shortcode"`
}) {
	if err := json.Unmarshal(data, &maps); err != nil {
		panic(err)
	}
	return
})

// Unicode returns the emoji for a shortcode (with or without colons), or ""
// for unknown and custom emoji.
func Unicode(shortcode string) string {
	return load().ToUnicode[strings.Trim(shortcode, ":")]
}

// Shortcode returns the Rocket.Chat shortcode (without colons) for an emoji,
// or "" if Rocket.Chat doesn't know it.
func Shortcode(emoji string) string {
	return load().ToShortcode[strings.ReplaceAll(emoji, "\ufe0f", "")]
}

var shortcodeRegex = regexp.MustCompile(`:[a-zA-Z0-9_+-]+:`)

// ReplaceShortcodes replaces every known `:shortcode:` in text with its emoji.
func ReplaceShortcodes(text string) string {
	if !strings.Contains(text, ":") {
		return text
	}
	return shortcodeRegex.ReplaceAllStringFunc(text, func(code string) string {
		if emoji := Unicode(code); emoji != "" {
			return emoji
		}
		return code
	})
}
