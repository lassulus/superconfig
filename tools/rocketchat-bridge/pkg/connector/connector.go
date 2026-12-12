// Package connector is the bridgev2 network connector for Rocket.Chat.
package connector

import (
	"context"
	_ "embed"
	"strings"
	"text/template"

	up "go.mau.fi/util/configupgrade"
	"gopkg.in/yaml.v3"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/commands"
	"maunium.net/go/mautrix/bridgev2/database"
)

type RocketConnector struct {
	Bridge *bridgev2.Bridge
	Config Config
}

var _ bridgev2.NetworkConnector = (*RocketConnector)(nil)

func (rc *RocketConnector) GetName() bridgev2.BridgeName {
	return bridgev2.BridgeName{
		DisplayName:          "Rocket.Chat",
		NetworkURL:           "https://rocket.chat",
		NetworkID:            "rocketchat",
		BeeperBridgeType:     "rocketchat-bridge",
		DefaultPort:          29335,
		DefaultCommandPrefix: "!rc",
	}
}

func (rc *RocketConnector) Init(bridge *bridgev2.Bridge) {
	rc.Bridge = bridge
	bridge.Commands.(*commands.Processor).AddHandlers(cmdChannels, cmdJoin)
}

func (rc *RocketConnector) Start(ctx context.Context) error {
	return nil
}

func (rc *RocketConnector) GetDBMetaTypes() database.MetaTypes {
	return database.MetaTypes{
		Portal:    func() any { return &PortalMetadata{} },
		Ghost:     func() any { return &GhostMetadata{} },
		Message:   func() any { return &MessageMetadata{} },
		UserLogin: func() any { return &UserLoginMetadata{} },
	}
}

type UserLoginMetadata struct {
	Server string `json:"server"`
	Token  string `json:"token"`
}

type PortalMetadata struct {
	// Rocket.Chat room type (c, p or d), it decides which API endpoints apply
	Type string `json:"type"`
	// room name, part of message links
	Name string `json:"name"`
}

type GhostMetadata struct {
	Username string `json:"username"`
}

type MessageMetadata struct {
	// Unix ms of the last edit bridged, to tell edits from other updates
	EditedAt int64 `json:"edited_at,omitempty"`
	// whether the last bridged state had reactions, to bridge removing the last one
	HasReactions bool `json:"has_reactions,omitempty"`
}

type Config struct {
	DisplaynameTemplate string `yaml:"displayname_template"`

	displaynameTemplate *template.Template
}

//go:embed example-config.yaml
var ExampleConfig string

type umConfig Config

func (c *Config) UnmarshalYAML(node *yaml.Node) error {
	if err := node.Decode((*umConfig)(c)); err != nil {
		return err
	}
	var err error
	c.displaynameTemplate, err = template.New("displayname").Parse(c.DisplaynameTemplate)
	return err
}

type DisplaynameParams struct {
	Name     string
	Username string
}

func (c *Config) FormatDisplayname(name, username string) string {
	if name == "" {
		name = username
	}
	var buf strings.Builder
	if err := c.displaynameTemplate.Execute(&buf, DisplaynameParams{Name: name, Username: username}); err != nil {
		return name
	}
	return buf.String()
}

func (rc *RocketConnector) GetConfig() (example string, data any, upgrader up.Upgrader) {
	return ExampleConfig, &rc.Config, &up.StructUpgrader{
		SimpleUpgrader: up.SimpleUpgrader(func(helper up.Helper) {
			helper.Copy(up.Str, "displayname_template")
		}),
		Base: ExampleConfig,
	}
}
