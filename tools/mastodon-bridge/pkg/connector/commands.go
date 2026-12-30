package connector

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"unicode"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2/commands"

	"mastodon-bridge/pkg/api"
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

var cmdPost = &commands.FullHandler{
	Name: "post",
	Help: commands.HelpMeta{
		Section:     commands.HelpSectionChats,
		Description: "Publish a post on Mastodon with the default visibility of the account",
		Args:        "<text>",
	},
	RequiresLogin: true,
	Func: func(ce *commands.Event) {
		text := strings.TrimSpace(ce.RawArgs)
		// the command is still in there when it isn't written in lowercase
		if len(strings.Fields(text)) > len(ce.Args) {
			_, text = splitCommand(text)
		}
		if text == "" {
			ce.Reply("Usage: `$cmdprefix post <text>`")
			return
		}
		st, err := ce.User.GetDefaultLogin().Client.(*MastodonClient).post(ce.Ctx, text)
		if err != nil {
			ce.Reply("Failed to post: %v", err)
			return
		}
		ce.Reply("Posted: %s", st.URL)
	},
}

// splitCommand splits off the first word of a message, in lowercase.
func splitCommand(text string) (command, rest string) {
	text = strings.TrimSpace(text)
	end := strings.IndexFunc(text, unicode.IsSpace)
	if end < 0 {
		return strings.ToLower(text), ""
	}
	return strings.ToLower(text[:end]), strings.TrimSpace(text[end:])
}

// post publishes text. It comes back on the stream like a post from another
// app and is shown then.
func (c *MastodonClient) post(ctx context.Context, text string) (*mastodon.Status, error) {
	if err := c.lengthCheck(text, ""); err != nil {
		return nil, err
	}
	return c.API.PostStatus(api.WithIdempotencyKey(ctx, string(newTxnID())), &mastodon.Toot{Status: text})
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
			reply = client.followError(ce.Command, ce.Args[0], err)
		}
		ce.Reply("%s", reply)
	}
}

// followError explains a failed follow or unfollow.
func (c *MastodonClient) followError(action, account string, err error) string {
	text := fmt.Sprintf("Failed to %s %s: %v", action, account, err)
	var apiErr *mastodon.APIError
	if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusForbidden {
		text += fmt.Sprintf("\n\nA login from before the bridge could follow accounts isn't allowed to change follows, `%s login` again renews it.", c.Main.Bridge.Config.CommandPrefix)
	}
	return text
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
