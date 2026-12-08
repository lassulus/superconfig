package connector

import (
	"context"
	"errors"
	"fmt"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/status"

	"rocketchat-bridge/pkg/rocketchat"
)

const (
	flowPassword = "password"
	flowToken    = "token"
)

func (rc *RocketConnector) GetLoginFlows() []bridgev2.LoginFlow {
	return []bridgev2.LoginFlow{{
		Name:        "Password",
		Description: "Log in with your username or email and password",
		ID:          flowPassword,
	}, {
		Name:        "Personal access token",
		Description: "Log in with a personal access token from Profile → Personal Access Tokens",
		ID:          flowToken,
	}}
}

func (rc *RocketConnector) CreateLogin(ctx context.Context, user *bridgev2.User, flowID string) (bridgev2.LoginProcess, error) {
	switch flowID {
	case flowPassword, flowToken:
		return &Login{Main: rc, User: user, Flow: flowID}, nil
	default:
		return nil, bridgev2.ErrInvalidLoginFlowID
	}
}

type Login struct {
	Main *RocketConnector
	User *bridgev2.User
	Flow string

	// kept for the two-factor step
	server, username, password string
}

var _ bridgev2.LoginProcessUserInput = (*Login)(nil)

func serverField() bridgev2.LoginInputDataField {
	return bridgev2.LoginInputDataField{
		Type:        bridgev2.LoginInputFieldTypeURL,
		ID:          "server",
		Name:        "Server",
		Description: "Address of the Rocket.Chat server, e.g. https://open.rocket.chat",
	}
}

func (l *Login) Start(ctx context.Context) (*bridgev2.LoginStep, error) {
	step := &bridgev2.LoginStep{Type: bridgev2.LoginStepTypeUserInput}
	if l.Flow == flowToken {
		step.StepID = "de.lassul.rocketchat.token"
		step.Instructions = "Create a personal access token under My Account → Personal Access Tokens " +
			"(without two-factor authentication), it shows the token and your user ID."
		step.UserInputParams = &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{
			serverField(),
			{Type: bridgev2.LoginInputFieldTypeUsername, ID: "user_id", Name: "User ID"},
			{Type: bridgev2.LoginInputFieldTypeToken, ID: "token", Name: "Personal access token"},
		}}
	} else {
		step.StepID = "de.lassul.rocketchat.password"
		step.UserInputParams = &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{
			serverField(),
			{Type: bridgev2.LoginInputFieldTypeUsername, ID: "username", Name: "Username or email"},
			{Type: bridgev2.LoginInputFieldTypePassword, ID: "password", Name: "Password"},
		}}
	}
	return step, nil
}

func (l *Login) Cancel() {}

func (l *Login) SubmitUserInput(ctx context.Context, input map[string]string) (*bridgev2.LoginStep, error) {
	if l.Flow == flowToken {
		client, err := rocketchat.NewClient(input["server"], input["user_id"], input["token"])
		if err != nil {
			return nil, err
		}
		me, err := client.Me(ctx)
		if err != nil {
			return nil, fmt.Errorf("token rejected: %w", err)
		}
		return l.finish(ctx, client, me)
	}

	if code, ok := input["code"]; ok {
		return l.passwordLogin(ctx, code)
	}
	l.server, l.username, l.password = input["server"], input["username"], input["password"]
	return l.passwordLogin(ctx, "")
}

func (l *Login) passwordLogin(ctx context.Context, code string) (*bridgev2.LoginStep, error) {
	client, result, err := rocketchat.Login(ctx, l.server, l.username, l.password, code)
	var apiErr *rocketchat.APIError
	if errors.As(err, &apiErr) && apiErr.ErrorType == "totp-required" {
		return &bridgev2.LoginStep{
			Type:         bridgev2.LoginStepTypeUserInput,
			StepID:       "de.lassul.rocketchat.2fa",
			Instructions: "Enter the code of your authenticator app or the one sent to your email.",
			UserInputParams: &bridgev2.LoginUserInputParams{Fields: []bridgev2.LoginInputDataField{{
				Type: bridgev2.LoginInputFieldType2FACode,
				ID:   "code",
				Name: "Two-factor code",
			}}},
		}, nil
	} else if err != nil {
		return nil, fmt.Errorf("login failed: %w", err)
	}
	return l.finish(ctx, client, &result.Me)
}

func (l *Login) finish(ctx context.Context, client *rocketchat.Client, me *rocketchat.User) (*bridgev2.LoginStep, error) {
	ul, err := l.User.NewLogin(ctx, &database.UserLogin{
		ID:         networkid.UserLoginID(me.ID),
		RemoteName: me.Username,
		RemoteProfile: status.RemoteProfile{
			Username: me.Username,
			Name:     me.Name,
		},
		Metadata: &UserLoginMetadata{
			Server: client.Server.String(),
			Token:  client.Token,
		},
	}, &bridgev2.NewLoginParams{DeleteOnConflict: true})
	if err != nil {
		return nil, fmt.Errorf("failed to save login: %w", err)
	}
	go ul.Client.Connect(ul.Log.WithContext(context.Background()))
	return &bridgev2.LoginStep{
		Type:         bridgev2.LoginStepTypeComplete,
		StepID:       "de.lassul.rocketchat.complete",
		Instructions: fmt.Sprintf("Logged in as %s on %s", me.Username, client.Server.Host),
		CompleteParams: &bridgev2.LoginCompleteParams{
			UserLoginID: ul.ID,
			UserLogin:   ul,
		},
	}, nil
}
