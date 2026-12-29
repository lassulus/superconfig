package connector

import (
	"context"
	"errors"
	"fmt"
	"net/http"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2/commands"
)

var cmdFollow = &commands.FullHandler{
	Name: "follow",
	Help: commands.HelpMeta{
		Section:     commands.HelpSectionChats,
		Description: "Follow a Mastodon account, its posts then show up in the timeline",
		Args:        "<@user@server>",
	},
	RequiresLogin: true,
	Func:          followCommand((*MastodonClient).follow),
}

var cmdUnfollow = &commands.FullHandler{
	Name: "unfollow",
	Help: commands.HelpMeta{
		Section:     commands.HelpSectionChats,
		Description: "Unfollow a Mastodon account or withdraw a follow request",
		Args:        "<@user@server>",
	},
	RequiresLogin: true,
	Func:          followCommand((*MastodonClient).unfollow),
}

func followCommand(do func(*MastodonClient, context.Context, string) (string, error)) func(*commands.Event) {
	return func(ce *commands.Event) {
		if len(ce.Args) != 1 {
			ce.Reply("Usage: `$cmdprefix %s <@user@server>`", ce.Command)
			return
		}
		client := ce.User.GetDefaultLogin().Client.(*MastodonClient)
		reply, err := do(client, ce.Ctx, ce.Args[0])
		if err != nil {
			reply = fmt.Sprintf("Failed to %s %s: %v", ce.Command, ce.Args[0], err)
			var apiErr *mastodon.APIError
			if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusForbidden {
				reply += "\n\nA login from before the bridge had this command isn't allowed to change follows, `$cmdprefix login` again renews it."
			}
		}
		ce.Reply("%s", reply)
	}
}

func (c *MastodonClient) follow(ctx context.Context, identifier string) (string, error) {
	acct, err := c.findAccount(ctx, identifier)
	if err != nil {
		return "", err
	}
	rel, err := c.API.AccountFollow(ctx, acct.ID)
	if err != nil {
		return "", err
	}
	// a remote account also counts as requested until its server answers
	if rel.Requested {
		return fmt.Sprintf("Sent a follow request to @%s", c.handleOf(acct)), nil
	}
	return fmt.Sprintf("You follow @%s now", c.handleOf(acct)), nil
}

func (c *MastodonClient) unfollow(ctx context.Context, identifier string) (string, error) {
	acct, err := c.findAccount(ctx, identifier)
	if err != nil {
		return "", err
	}
	if _, err = c.API.AccountUnfollow(ctx, acct.ID); err != nil {
		return "", err
	}
	return fmt.Sprintf("You don't follow @%s any more", c.handleOf(acct)), nil
}
