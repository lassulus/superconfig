// mastodon-bridge bridges a Mastodon account to Matrix as a client of the
// Mastodon client API, on mautrix-go's bridgev2.
package main

import (
	"maunium.net/go/mautrix/bridgev2/matrix/mxmain"

	"mastodon-bridge/pkg/connector"
)

var m = mxmain.BridgeMain{
	Name:        "mastodon-bridge",
	URL:         "https://knot.lassul.us/lass.pds.lassul.us/superconfig",
	Description: "A Matrix bridge for Mastodon accounts.",
	Version:     "0.1.0",
	Connector:   &connector.MastodonConnector{},
}

func main() {
	m.Run()
}
