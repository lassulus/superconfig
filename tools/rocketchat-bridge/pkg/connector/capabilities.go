package connector

import (
	"context"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/event"
)

func (rc *RocketConnector) GetCapabilities() *bridgev2.NetworkGeneralCapabilities {
	return &bridgev2.NetworkGeneralCapabilities{}
}

func (rc *RocketConnector) GetBridgeInfoVersion() (info, capabilities int) {
	return 1, 1
}

// Rocket.Chat's default Message_MaxAllowedSize and FileUpload_MaxFileSize
const (
	maxTextLength = 5000
	maxFileSize   = 100 * 1024 * 1024
)

var fileCaps = &event.FileFeatures{
	MimeTypes:        map[string]event.CapabilitySupportLevel{"*/*": event.CapLevelFullySupported},
	Caption:          event.CapLevelFullySupported,
	MaxCaptionLength: maxTextLength,
	MaxSize:          maxFileSize,
}

var roomCaps = &event.RoomFeatures{
	ID: "de.lassul.rocketchat.capabilities.2026_12_05",
	Formatting: event.FormattingFeatureMap{
		event.FmtBold:          event.CapLevelFullySupported,
		event.FmtItalic:        event.CapLevelFullySupported,
		event.FmtStrikethrough: event.CapLevelFullySupported,
		event.FmtInlineCode:    event.CapLevelFullySupported,
		event.FmtCodeBlock:     event.CapLevelFullySupported,
		event.FmtSpoiler:       event.CapLevelFullySupported,
		event.FmtBlockquote:    event.CapLevelFullySupported,
		event.FmtInlineLink:    event.CapLevelFullySupported,
		event.FmtUserLink:      event.CapLevelFullySupported,
		event.FmtAtRoomMention: event.CapLevelFullySupported,
		event.FmtUnorderedList: event.CapLevelFullySupported,
		event.FmtOrderedList:   event.CapLevelFullySupported,
		event.FmtHeaders:       event.CapLevelFullySupported,
	},
	File: event.FileFeatureMap{
		event.MsgImage:    fileCaps,
		event.MsgVideo:    fileCaps,
		event.MsgAudio:    fileCaps,
		event.MsgFile:     fileCaps,
		event.CapMsgGIF:   fileCaps,
		event.CapMsgVoice: fileCaps,
	},
	MaxTextLength:       maxTextLength,
	Reply:               event.CapLevelFullySupported,
	Thread:              event.CapLevelFullySupported,
	Edit:                event.CapLevelFullySupported,
	Delete:              event.CapLevelFullySupported,
	Reaction:            event.CapLevelFullySupported,
	ReadReceipts:        true,
	TypingNotifications: true,
}

func (c *RocketClient) GetCapabilities(ctx context.Context, portal *bridgev2.Portal) *event.RoomFeatures {
	return roomCaps
}
