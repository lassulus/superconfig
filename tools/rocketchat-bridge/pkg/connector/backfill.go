package connector

import (
	"context"
	"slices"
	"strconv"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/networkid"
)

var _ bridgev2.BackfillingNetworkAPI = (*RocketClient)(nil)

func (c *RocketClient) FetchMessages(ctx context.Context, params bridgev2.FetchMessagesParams) (*bridgev2.FetchMessagesResponse, error) {
	room, err := c.room(ctx, string(params.Portal.ID))
	if err != nil {
		return nil, err
	}
	var oldest, latest time.Time
	switch {
	case params.Forward && params.AnchorMessage != nil:
		oldest = params.AnchorMessage.Timestamp
	case params.Cursor != "":
		ms, err := strconv.ParseInt(string(params.Cursor), 10, 64)
		if err != nil {
			return nil, err
		}
		latest = time.UnixMilli(ms)
	case params.AnchorMessage != nil:
		latest = params.AnchorMessage.Timestamp
	}
	history, err := c.API.History(ctx, room, oldest, latest, params.Count)
	if err != nil {
		return nil, err
	}
	resp := &bridgev2.FetchMessagesResponse{
		Forward: params.Forward,
		HasMore: len(history) >= params.Count,
	}
	if len(history) > 0 {
		resp.Cursor = networkid.PaginationCursor(strconv.FormatInt(history[len(history)-1].TS.UnixMilli(), 10))
	}
	slices.Reverse(history)
	for _, msg := range history {
		c.rememberUser(msg.User.ID, msg.User.Username)
		if msg.Type != "" && renderSystemMessage(&msg) == "" {
			continue
		}
		converted, err := c.convertMessage(ctx, params.Portal, c.Main.Bridge.Bot, &msg)
		if err != nil {
			zerolog.Ctx(ctx).Err(err).Str("message_id", msg.ID).Msg("Failed to convert message for backfill")
			continue
		}
		resp.Messages = append(resp.Messages, &bridgev2.BackfillMessage{
			ConvertedMessage: converted,
			Sender:           c.sender(msg.User.ID),
			ID:               networkid.MessageID(msg.ID),
			TxnID:            txnID(&msg),
			Timestamp:        msg.TS.Time,
			StreamOrder:      msg.TS.UnixMilli(),
			Reactions:        c.reactions(ctx, &msg),
		})
	}
	if params.Forward {
		c.mu.Lock()
		if state := c.rooms[room.ID]; state != nil {
			resp.ReadUpTo = state.lastSeen
		}
		c.mu.Unlock()
	}
	return resp, nil
}
