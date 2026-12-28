package connector

import (
	"context"
	"fmt"
	"net/url"
	"strings"

	"github.com/mattn/go-mastodon"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/status"

	"mastodon-bridge/pkg/api"
)

const flowOAuth = "oauth"

func (mc *MastodonConnector) GetLoginFlows() []bridgev2.LoginFlow {
	return []bridgev2.LoginFlow{{
		Name:        "OAuth",
		Description: "Authorize the bridge on your Mastodon server",
		ID:          flowOAuth,
	}}
}

func (mc *MastodonConnector) CreateLogin(ctx context.Context, user *bridgev2.User, flowID string) (bridgev2.LoginProcess, error) {
	if flowID != flowOAuth {
		return nil, bridgev2.ErrInvalidLoginFlowID
	}
	return &Login{User: user}, nil
}

type Login struct {
	User *bridgev2.User

	server string
	app    *mastodon.Application
}

var _ bridgev2.LoginProcessUserInput = (*Login)(nil)

func (l *Login) Start(ctx context.Context) (*bridgev2.LoginStep, error) {
	return &bridgev2.LoginStep{
		Type:   bridgev2.LoginStepTypeUserInput,
		StepID: "de.lassul.mastodon.server",
		UserInputParams: &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{{
			Type:        bridgev2.LoginInputFieldTypeURL,
			ID:          "server",
			Name:        "Server",
			Description: "Your Mastodon server, e.g. example.social",
		}}},
	}, nil
}

func (l *Login) Cancel() {}

func normalizeServer(input string) (string, error) {
	input = strings.TrimSpace(input)
	if !strings.Contains(input, "://") {
		input = "https://" + input
	}
	u, err := url.Parse(input)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("%q is not a server address", input)
	}
	return u.Scheme + "://" + u.Host, nil
}

func (l *Login) SubmitUserInput(ctx context.Context, input map[string]string) (*bridgev2.LoginStep, error) {
	if code, ok := input["code"]; ok {
		return l.finish(ctx, strings.TrimSpace(code))
	}
	server, err := normalizeServer(input["server"])
	if err != nil {
		return nil, err
	}
	app, err := api.RegisterApp(ctx, server)
	if err != nil {
		return nil, fmt.Errorf("failed to register the bridge on %s: %w", server, err)
	}
	l.server, l.app = server, app
	return &bridgev2.LoginStep{
		Type:         bridgev2.LoginStepTypeUserInput,
		StepID:       "de.lassul.mastodon.code",
		Instructions: "Open " + app.AuthURI + " , log in, allow access and paste the code Mastodon shows.",
		UserInputParams: &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{{
			Type: bridgev2.LoginInputFieldTypeToken,
			ID:   "code",
			Name: "Authorization code",
		}}},
	}, nil
}

func (l *Login) finish(ctx context.Context, code string) (*bridgev2.LoginStep, error) {
	client := api.New(l.server, l.app.ClientID, l.app.ClientSecret, "")
	if err := client.GetUserAccessToken(ctx, code, api.RedirectURI); err != nil {
		return nil, fmt.Errorf("the code was not accepted: %w", err)
	}
	me, err := client.GetAccountCurrentUser(ctx)
	if err != nil {
		return nil, err
	}
	instance, err := client.Instance(ctx)
	if err != nil {
		return nil, err
	}
	myHandle := handle(me.Acct, instance.Domain)
	ul, err := l.User.NewLogin(ctx, &database.UserLogin{
		ID:         networkid.UserLoginID(myHandle),
		RemoteName: "@" + myHandle,
		RemoteProfile: status.RemoteProfile{
			Username: myHandle,
			Name:     me.DisplayName,
		},
		Metadata: &UserLoginMetadata{
			Server:       l.server,
			ClientID:     l.app.ClientID,
			ClientSecret: l.app.ClientSecret,
			Token:        client.Config.AccessToken,
			AccountID:    string(me.ID),
			Domain:       instance.Domain,
		},
	}, &bridgev2.NewLoginParams{DeleteOnConflict: true})
	if err != nil {
		return nil, fmt.Errorf("failed to save login: %w", err)
	}
	go ul.Client.Connect(ul.Log.WithContext(context.Background()))
	return &bridgev2.LoginStep{
		Type:         bridgev2.LoginStepTypeComplete,
		StepID:       "de.lassul.mastodon.complete",
		Instructions: "Logged in as @" + myHandle,
		CompleteParams: &bridgev2.LoginCompleteParams{
			UserLoginID: ul.ID,
			UserLogin:   ul,
		},
	}, nil
}
