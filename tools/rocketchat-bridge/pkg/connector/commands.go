package connector

import (
	"fmt"
	"slices"
	"strings"

	"maunium.net/go/mautrix/bridgev2/commands"

	"rocketchat-bridge/pkg/rocketchat"
)

var cmdChannels = &commands.FullHandler{
	Name: "channels",
	Help: commands.HelpMeta{
		Section:     commands.HelpSectionChats,
		Description: "List the public channels of the Rocket.Chat server, optionally only those whose name contains the search",
		Args:        "[search]",
	},
	RequiresLogin: true,
	Func: func(ce *commands.Event) {
		client := ce.User.GetDefaultLogin().Client.(*RocketClient)
		channels, err := client.API.Channels(ce.Ctx)
		if err != nil {
			ce.Reply("Failed to list channels: %v", err)
			return
		}
		slices.SortFunc(channels, func(a, b rocketchat.Room) int { return strings.Compare(a.Name, b.Name) })
		search := strings.ToLower(ce.RawArgs)
		client.mu.Lock()
		var lines []string
		for _, channel := range channels {
			if !strings.Contains(strings.ToLower(channel.Name), search) {
				continue
			}
			line := fmt.Sprintf("* `%s` (%d members)", channel.Name, channel.UsersCount)
			if client.rooms[channel.ID] != nil {
				line += ", joined"
			}
			lines = append(lines, line)
		}
		client.mu.Unlock()
		ce.Reply("%d channels, join one with `$cmdprefix join <name>`:\n\n%s", len(lines), strings.Join(lines, "\n"))
	},
}

var cmdJoin = &commands.FullHandler{
	Name: "join",
	Help: commands.HelpMeta{
		Section:     commands.HelpSectionChats,
		Description: "Join a public Rocket.Chat channel, which bridges it",
		Args:        "<name>",
	},
	RequiresLogin: true,
	Func: func(ce *commands.Event) {
		if len(ce.Args) != 1 {
			ce.Reply("Usage: `$cmdprefix join <name>`")
			return
		}
		client := ce.User.GetDefaultLogin().Client.(*RocketClient)
		if err := client.API.JoinChannel(ce.Ctx, strings.TrimPrefix(ce.Args[0], "#")); err != nil {
			ce.Reply("Failed to join %s: %v", ce.Args[0], err)
			return
		}
		ce.Reply("Joined %s, the room appears in a moment", ce.Args[0])
	},
}
