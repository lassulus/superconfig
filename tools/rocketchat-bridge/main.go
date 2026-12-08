// rocketchat-bridge is a Matrix-Rocket.Chat puppeting bridge on mautrix-go.
package main

import (
	"maunium.net/go/mautrix/bridgev2/matrix/mxmain"

	"rocketchat-bridge/pkg/connector"
)

var m = mxmain.BridgeMain{
	Name:        "rocketchat-bridge",
	URL:         "https://knot.lassul.us/lass.pds.lassul.us/superconfig",
	Description: "A Matrix-Rocket.Chat puppeting bridge.",
	Version:     "0.1.0",
	Connector:   &connector.RocketConnector{},
}

func main() {
	m.Run()
}
