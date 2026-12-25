// Package imessage bridges the sandboxed IMessageAgent (Swift; reads chat.db, sends via Messages)
// into the engine. The agent runs as a child process with no network access; we talk over its stdin/stdout.
package imessage

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/ipc"
	"frequency/core/internal/store"
)

type Connector struct {
	acct      store.Account
	sink      connector.Sink
	agentPath string

	mu   sync.Mutex
	cmd  *exec.Cmd
	peer *ipc.Peer
	stop context.CancelFunc
}

func New(agentPath string) func(store.Account, connector.Sink) (connector.Connector, error) {
	return func(a store.Account, s connector.Sink) (connector.Connector, error) {
		if _, err := os.Stat(agentPath); err != nil {
			return nil, fmt.Errorf("iMessage helper missing at %s", agentPath)
		}
		return &Connector{acct: a, sink: s, agentPath: agentPath}, nil
	}
}

func (c *Connector) Network() string { return "imessage" }

// agentMessage is one row the agent read from chat.db.
type agentMessage struct {
	RowID     int64  `json:"rowid"`
	GUID      string `json:"guid"`
	ChatGUID  string `json:"chat_guid"`
	ChatTitle string `json:"chat_title"`
	IsGroup   bool   `json:"is_group"`
	Sender    string `json:"sender"`
	Name      string `json:"sender_name"`
	FromMe    bool   `json:"is_from_me"`
	TS        int64  `json:"ts"`
	Text      string `json:"text"`
	Kind      string `json:"kind"`
	ReplyTo   string `json:"reply_to,omitempty"`
	Live      bool   `json:"live"` // arrived while running (vs. backfill) → notify
	Attach    []struct {
		Path string `json:"path"`
		Mime string `json:"mime"`
		Name string `json:"name"`
		Size int64  `json:"size"`
	} `json:"attachments,omitempty"`
}

func (c *Connector) Start(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	c.mu.Lock()
	c.stop = cancel
	c.mu.Unlock()
	go c.supervise(ctx)
	return nil
}

// supervise keeps the agent running, restarting it with backoff if it exits.
func (c *Connector) supervise(ctx context.Context) {
	backoff := time.Second
	for ctx.Err() == nil {
		started := time.Now()
		err := c.runAgent(ctx)
		if ctx.Err() != nil {
			return
		}
		slog.Warn("imessage agent exited", "err", err)
		if time.Since(started) > time.Minute {
			backoff = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, time.Minute)
	}
}

func (c *Connector) runAgent(ctx context.Context) error {
	cmd := exec.CommandContext(ctx, c.agentPath)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	peer := ipc.NewPeer(stdout, stdin)
	c.mu.Lock()
	c.cmd, c.peer = cmd, peer
	c.mu.Unlock()

	go func() {
		_ = peer.Run(nil, c.onEvent)
	}()

	since, _ := c.sink.Store().SyncState(ctx, c.acct.ID, "last_rowid")
	sinceRow, _ := strconv.ParseInt(since, 10, 64)
	if err := peer.Call("start", map[string]any{"since_rowid": sinceRow, "backfill_days": 30}, nil); err != nil {
		c.sink.AccountState(c.acct.ID, "error", err.Error())
	}
	err = cmd.Wait()
	c.mu.Lock()
	c.cmd, c.peer = nil, nil
	c.mu.Unlock()
	return err
}

func (c *Connector) onEvent(event string, data json.RawMessage) {
	ctx := context.Background()
	switch event {
	case "state":
		var s struct{ State, Detail string }
		if json.Unmarshal(data, &s) == nil {
			c.sink.AccountState(c.acct.ID, s.State, s.Detail)
		}
	case "messages":
		var batch []agentMessage
		if err := json.Unmarshal(data, &batch); err != nil {
			slog.Error("imessage batch", "err", err)
			return
		}
		c.ingest(ctx, batch)
	case "receipts":
		var r map[string]string
		if json.Unmarshal(data, &r) != nil {
			return
		}
		st := c.sink.Store()
		var touched []int64
		for guid, status := range r {
			var chatID int64
			if st.DB.QueryRowContext(ctx, `UPDATE messages SET status = ? WHERE remote_id = ? AND is_from_me = 1
				AND chat_id IN (SELECT id FROM chats WHERE account_id = ?)
				AND NOT (status = 'read' OR (status = 'delivered' AND ? = 'delivered')) RETURNING chat_id`,
				status, guid, c.acct.ID, status).Scan(&chatID) == nil {
				touched = append(touched, chatID)
			}
		}
		if len(touched) > 0 {
			c.sink.ChatsChanged(touched...)
		}
	case "edits": // edited or unsent messages (Messages keeps the latest text in chat.db)
		var r map[string]struct {
			Text     string `json:"text"`
			EditedTS int64  `json:"edited_ts"`
			Deleted  bool   `json:"deleted"`
		}
		if json.Unmarshal(data, &r) != nil {
			return
		}
		st := c.sink.Store()
		var touched []int64
		for guid, e := range r {
			var chatID int64
			var err error
			if e.Deleted {
				err = st.DB.QueryRowContext(ctx, `UPDATE messages SET deleted = 1, body = '' WHERE remote_id = ? AND deleted = 0
					AND chat_id IN (SELECT id FROM chats WHERE account_id = ?) RETURNING chat_id`, guid, c.acct.ID).Scan(&chatID)
			} else {
				err = st.DB.QueryRowContext(ctx, `UPDATE messages SET body = ?, edited_ts = ? WHERE remote_id = ? AND (body != ? OR edited_ts != ?)
					AND chat_id IN (SELECT id FROM chats WHERE account_id = ?) RETURNING chat_id`, e.Text, e.EditedTS, guid, e.Text, e.EditedTS, c.acct.ID).Scan(&chatID)
			}
			if err == nil {
				touched = append(touched, chatID)
			}
		}
		if len(touched) > 0 {
			c.sink.ChatsChanged(touched...)
		}
	}
}

func (c *Connector) ingest(ctx context.Context, batch []agentMessage) {
	st := c.sink.Store()
	chatIDs := map[int64]struct{}{}
	var maxRow int64
	for _, m := range batch {
		maxRow = max(maxRow, m.RowID)
		kind := "dm"
		if m.IsGroup {
			kind = "group"
		}
		chatID, err := st.UpsertChat(ctx, c.acct.ID, store.ChatInfo{RemoteID: m.ChatGUID, Kind: kind, Title: m.ChatTitle})
		if err != nil {
			slog.Error("imessage chat", "err", err)
			continue
		}
		chatIDs[chatID] = struct{}{}
		if m.Kind == "reaction" || m.Kind == "reaction_remove" {
			sender := m.Sender
			if m.FromMe {
				sender = "me"
			}
			_, _ = st.ApplyReaction(ctx, chatID, m.ReplyTo, store.Reaction{Key: m.Text, Sender: sender, FromMe: m.FromMe}, m.Kind == "reaction_remove")
			continue
		}
		if m.FromMe && c.claimOutgoing(ctx, chatID, m) {
			continue
		}
		msgKind := m.Kind
		if msgKind == "" {
			msgKind = "text"
		}
		id, inserted, err := st.InsertMessage(ctx, store.Message{
			ChatID: chatID, RemoteID: m.GUID, SenderID: m.Sender, SenderName: m.Name,
			IsFromMe: m.FromMe, TS: m.TS, Kind: msgKind, Body: m.Text, ReplyTo: m.ReplyTo,
		})
		if err != nil {
			slog.Error("imessage insert", "err", err)
			continue
		}
		if inserted {
			for _, a := range m.Attach {
				_, _ = st.DB.ExecContext(ctx, `INSERT INTO attachments (message_id, mime, name, size, local_path) VALUES (?, ?, ?, ?, ?)`,
					id, a.Mime, a.Name, a.Size, a.Path)
			}
			if m.Live && !m.FromMe {
				c.sink.Notify(c.acct.ID, chatID, id)
			}
		}
	}
	if maxRow > 0 {
		_ = st.SetSyncState(ctx, c.acct.ID, "last_rowid", strconv.FormatInt(maxRow, 10))
	}
	if len(chatIDs) > 0 {
		ids := make([]int64, 0, len(chatIDs))
		for id := range chatIDs {
			ids = append(ids, id)
		}
		c.sink.ChatsChanged(ids...)
	}
}

// claimOutgoing links a message we sent through AppleScript (which returns no id) to the row
// that then shows up in chat.db, instead of inserting a duplicate.
func (c *Connector) claimOutgoing(ctx context.Context, chatID int64, m agentMessage) bool {
	res, err := c.sink.Store().DB.ExecContext(ctx, `
		UPDATE messages SET remote_id = ?, status = CASE WHEN status IN ('sending','sent') THEN 'sent' ELSE status END
		WHERE id = (SELECT id FROM messages WHERE chat_id = ? AND is_from_me = 1 AND remote_id IS NULL
		            AND body = ? AND ts > ? ORDER BY ts LIMIT 1)`,
		m.GUID, chatID, m.Text, m.TS-5*60*1000)
	if err != nil {
		return false
	}
	n, _ := res.RowsAffected()
	return n > 0
}

// Send goes through the Frequency app (not the helper): macOS asks you once to let Frequency
// control Messages, and that permission belongs to the app.
func (c *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if err := out.GoingOut(); err != nil { // Messages takes the file at once and uploads it itself
		return "", err
	}
	err := c.sink.UICall("imessage.send", map[string]any{"chat_guid": out.ChatRemoteID, "text": out.Text, "files": out.Files}, nil)
	// AppleScript gives no message id; claimOutgoing fills remote_id when chat.db shows the row.
	return "", err
}

// MarkRead: Messages has no supported API for read receipts without opening the conversation.
func (c *Connector) MarkRead(ctx context.Context, chatRemoteID string) error { return nil }

func (c *Connector) Stop() {
	c.mu.Lock()
	stop := c.stop
	c.mu.Unlock()
	if stop != nil {
		stop()
	}
}

var _ = errors.New

// Avatar asks the helper for the macOS Contacts photo of a 1:1 chat's person.
func (c *Connector) Avatar(ctx context.Context, chatRemoteID, kind string) (string, error) {
	parts := strings.Split(chatRemoteID, ";")
	if kind != "dm" || len(parts) != 3 {
		return "", nil
	}
	c.mu.Lock()
	p := c.peer
	c.mu.Unlock()
	if p == nil {
		return "", errors.New("helper not running")
	}
	dir := filepath.Join(c.sink.DataDir(), "avatars")
	_ = os.MkdirAll(dir, 0o700)
	var res struct {
		Path string `json:"path"`
	}
	err := p.Call("avatar", map[string]any{"handle": parts[2], "dir": dir}, &res)
	return res.Path, err
}
