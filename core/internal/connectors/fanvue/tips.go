package fanvue

import (
	"context"
	"fmt"
	"log/slog"
	"net/url"
	"strings"
	"time"

	"frequency/core/internal/store"
)

// Tips and paid unlocks don't come through the chat endpoints, so they're read from the earnings
// feed (needs the read:insights scope) and shown in the fan's chat as a line like "💰 Tipped $5.00".
// One small request every 30 s.
const earnEvery = 30 * time.Second

type earning struct {
	Date        string  `json:"date"`
	Gross       int     `json:"gross"`
	Source      string  `json:"source"`
	OrderID     string  `json:"transactionOrderId"`
	MessageUUID *string `json:"messageUuid"`
	TipContext  *string `json:"tipContext"`
	User        *struct {
		UUID        string  `json:"uuid"`
		Handle      string  `json:"handle"`
		DisplayName string  `json:"displayName"`
		Nickname    *string `json:"nickname"`
	} `json:"user"`
}

func (c *Connector) earningsPath() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.earnPath == "" {
		return "/insights/earnings"
	}
	return c.earnPath
}

// pollEarnings adds new tips and unlocks to the fans' chats. First run: the last 7 days, silently.
func (c *Connector) pollEarnings(ctx context.Context) error {
	st := c.sink.Store()
	last, _ := st.SyncState(ctx, c.acct.ID, "earn:since")
	first := last == ""
	since := time.Now().Add(-7 * 24 * time.Hour)
	if !first {
		if t, err := time.Parse(time.RFC3339, last); err == nil {
			since = t.Add(-26 * time.Hour) // payment dates can be day-precision; duplicates are ignored
		}
	}
	q := url.Values{"startDate": {since.UTC().Format(time.RFC3339)}, "source": {"tip,message"}, "size": {"50"}}
	var touched []int64
	cursor := ""
	for p := 0; p < 4; p++ {
		if cursor != "" {
			q.Set("cursor", cursor)
		}
		var res struct {
			Data       []earning `json:"data"`
			NextCursor *string   `json:"nextCursor"`
		}
		err := c.cl.do(ctx, "GET", c.earningsPath()+"?"+q.Encode(), nil, &res)
		if err != nil && strings.Contains(err.Error(), ": 404") && c.earningsPath() == "/insights/earnings" {
			c.mu.Lock()
			c.earnPath = "/v1/insights/earnings"
			c.mu.Unlock()
			err = c.cl.do(ctx, "GET", c.earningsPath()+"?"+q.Encode(), nil, &res)
		}
		if err != nil {
			return err
		}
		for _, e := range res.Data {
			if id := c.addEarning(ctx, e, !first); id != 0 {
				touched = append(touched, id)
			}
		}
		if res.NextCursor == nil || *res.NextCursor == "" {
			break
		}
		cursor = *res.NextCursor
	}
	if first || len(touched) > 0 || time.Since(c.lastEarnSyncSave) >= time.Hour {
		_ = st.SetSyncState(ctx, c.acct.ID, "earn:since", time.Now().UTC().Format(time.RFC3339))
		c.lastEarnSyncSave = time.Now()
	}
	if len(touched) > 0 {
		c.sink.ChatsChanged(touched...)
	}
	return nil
}

func (c *Connector) addEarning(ctx context.Context, e earning, live bool) int64 {
	if e.User == nil || e.User.UUID == "" || e.OrderID == "" || e.Gross <= 0 {
		return 0
	}
	amount := fmt.Sprintf("$%.2f", float64(e.Gross)/100)
	var body string
	switch e.Source {
	case "tip":
		body = "💰 Tipped you " + amount
		if e.TipContext != nil && *e.TipContext == "post" {
			body += " on a post"
		}
	case "message":
		body = "🔓 Unlocked your " + amount + " message"
	default:
		return 0
	}
	st := c.sink.Store()
	name := e.User.DisplayName
	if e.User.Nickname != nil && strings.TrimSpace(*e.User.Nickname) != "" {
		name = *e.User.Nickname
	}
	if name == "" {
		name = "@" + e.User.Handle
	}
	chatID, err := st.UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: e.User.UUID, Kind: "dm", Title: name})
	if err != nil {
		return 0
	}
	// When: right after the chat message it belongs to, else the payment time (or now, if Fanvue
	// only gave the day and it's new).
	var ts int64
	if e.MessageUUID != nil && *e.MessageUUID != "" {
		_ = st.DB.QueryRowContext(ctx, `SELECT ts + 1 FROM messages WHERE chat_id = ? AND remote_id = ?`, chatID, *e.MessageUUID).Scan(&ts)
	}
	if ts == 0 {
		if t, err := time.Parse(time.RFC3339Nano, e.Date); err == nil {
			ts = t.UnixMilli()
			if live && t.Hour() == 0 && t.Minute() == 0 && t.Second() == 0 && time.Since(t) < 26*time.Hour {
				ts = time.Now().UnixMilli()
			}
		} else {
			ts = time.Now().UnixMilli()
		}
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, RemoteID: "earn:" + e.OrderID, SenderID: e.User.UUID,
		SenderName: name, TS: ts, Kind: "text", Body: body})
	if err != nil || !inserted {
		return 0
	}
	if live {
		slog.Info("fanvue earning", "source", e.Source)
		c.sink.Notify(c.acct.ID, chatID, id)
	} else {
		// Old history: don't count it as unread.
		_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET unread = MAX(unread - 1, 0) WHERE id = ?`, chatID)
	}
	return chatID
}
