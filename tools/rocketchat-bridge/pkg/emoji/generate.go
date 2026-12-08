//go:build ignore

// Regenerates emoji.json from the emojibase data Rocket.Chat 8.x uses for its
// native emoji (apps/meteor/app/emoji-native/lib/generateEmojiData.ts):
// joypixels shortcodes, falling back to the emojibase ones, skin tones as
// their own shortcodes or `<primary>_tone<N>`, plus the legacy emojione codes.
//
//	go run generate.go
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
)

const base = "https://cdn.jsdelivr.net/npm/emojibase-data@16.0.3/en/"

type emojiData struct {
	Hexcode string  `json:"hexcode"`
	Emoji   string  `json:"emoji"`
	Group   *int    `json:"group"`
	Skins   []skin  `json:"skins"`
	Tone    any     `json:"tone"`
	Type    int     `json:"type"`
	Version float64 `json:"version"`
}

type skin struct {
	Hexcode string `json:"hexcode"`
	Emoji   string `json:"emoji"`
	Tone    any    `json:"tone"`
}

var legacy = map[string]string{
	"bride_with_veil_tone1": "👰🏻", "bride_with_veil_tone2": "👰🏼", "bride_with_veil_tone3": "👰🏽",
	"bride_with_veil_tone4": "👰🏾", "bride_with_veil_tone5": "👰🏿", "bride_with_veil": "👰",
	"digit_zero": "0️⃣", "digit_one": "1️⃣", "digit_two": "2️⃣", "digit_three": "3️⃣", "digit_four": "4️⃣",
	"digit_five": "5️⃣", "digit_six": "6️⃣", "digit_seven": "7️⃣", "digit_eight": "8️⃣", "digit_nine": "9️⃣",
	"pound_symbol": "#️⃣", "asterisk_symbol": "*️⃣",
	"tone1": "🏻", "tone2": "🏼", "tone3": "🏽", "tone4": "🏾", "tone5": "🏿",
}

func fetch(path string, into any) {
	resp, err := http.Get(base + path)
	if err != nil {
		panic(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		panic(fmt.Sprintf("%s: %s", path, resp.Status))
	}
	if err = json.NewDecoder(resp.Body).Decode(into); err != nil {
		panic(err)
	}
}

func codes(entry any) []string {
	switch v := entry.(type) {
	case string:
		return []string{v}
	case []any:
		out := make([]string, 0, len(v))
		for _, s := range v {
			out = append(out, s.(string))
		}
		return out
	}
	return nil
}

func tones(t any) string {
	switch v := t.(type) {
	case float64:
		return strconv.Itoa(int(v))
	case []any:
		parts := make([]string, 0, len(v))
		for _, n := range v {
			parts = append(parts, strconv.Itoa(int(n.(float64))))
		}
		return strings.Join(parts, "-")
	}
	return ""
}

func isRegionalIndicator(hexcode string) bool {
	if strings.Contains(hexcode, "-") {
		return false
	}
	cp, err := strconv.ParseInt(hexcode, 16, 32)
	return err == nil && cp >= 0x1f1e6 && cp <= 0x1f1ff
}

func main() {
	var data []emojiData
	var joypixels, emojibase map[string]any
	fetch("data.json", &data)
	fetch("shortcodes/joypixels.json", &joypixels)
	fetch("shortcodes/emojibase.json", &emojibase)
	shortcodes := func(hexcode string) []string {
		if entry, ok := joypixels[hexcode]; ok {
			return codes(entry)
		}
		return codes(emojibase[hexcode])
	}

	// shortcode -> emoji, and emoji -> the shortcode Rocket.Chat lists first
	toUnicode := map[string]string{}
	toShortcode := map[string]string{}
	add := func(emoji string, names []string) {
		for _, name := range names {
			toUnicode[name] = emoji
		}
		if key := strings.ReplaceAll(emoji, "\ufe0f", ""); toShortcode[key] == "" && len(names) > 0 {
			toShortcode[key] = names[0]
		}
	}
	for _, e := range data {
		if (e.Group == nil && !isRegionalIndicator(e.Hexcode)) || (e.Group != nil && (*e.Group == 2 || *e.Group > 9)) {
			continue
		}
		names := shortcodes(e.Hexcode)
		if len(names) == 0 {
			continue
		}
		add(e.Emoji, names)
		for _, s := range e.Skins {
			if s.Tone == nil {
				continue
			}
			add(s.Emoji, append(shortcodes(s.Hexcode), fmt.Sprintf("%s_tone%s", names[0], tones(s.Tone))))
		}
	}
	for name, emoji := range legacy {
		if _, ok := toUnicode[name]; !ok {
			add(emoji, []string{name})
		}
	}

	out, err := json.MarshalIndent(map[string]map[string]string{
		"to_unicode":   toUnicode,
		"to_shortcode": toShortcode,
	}, "", "\t")
	if err != nil {
		panic(err)
	}
	if err = os.WriteFile("emoji.json", append(out, '\n'), 0o644); err != nil {
		panic(err)
	}
}
