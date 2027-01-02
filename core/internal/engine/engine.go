// Package engine wires the store, rate limiter, outbox and connectors, and serves the UI over IPC.
package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"runtime/debug"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/connectors/gmail"
	"frequency/core/internal/ipc"
	"frequency/core/internal/linkpreview"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/ratelimit"
	"frequency/core/internal/store"
	"frequency/core/internal/vpn"
)

// Factory builds a connector for an account. Registered per network in main.
type Factory func(acct store.Account, sink connector.Sink) (connector.Connector, error)

type Engine struct {
	store   *store.Store
	limiter *ratelimit.Limiter
	ui      *ipc.Peer
	out     *outbox

	factories map[string]Factory
	dataDir   string
	Gmail     *gmail.Hub
	Linkers   map[string]Linker
	Previews     *linkpreview.Fetcher
	VPN          *vpn.Manager
	OnMemoryTrim        func(context.Context)
	maintenanceInterval time.Duration // defaults to 10m; overridden in tests
	ai                  aiState
	link                linking
	lastSend            atomic.Int64 // newest sendTime handed out
	lastTrim            atomic.Int64 // unix nanos of last memory.trim
	maintRunning        atomic.Bool
	trimCh              chan struct{}
	maintMu             sync.Mutex
	maintCancel         context.CancelFunc
	wg                  sync.WaitGroup

	fanvueLogins, fanvueBackups atomic.Int64 // sign-ins started, so a replaced one can tell what replaced it

	mu    sync.Mutex
	conns map[int64]connector.Connector

	// coalesced "chats_changed" pings
	cmu          sync.Mutex
	netCh        chan struct{} // closed when the network comes back (see signalNetworkBack)
	changed      map[int64]struct{}
	flush        *time.Timer
	firstChanged time.Time
	lastState    map[int64]string
}

func New(st *store.Store, ui *ipc.Peer, factories map[string]Factory, dataDir string) *Engine {
	e := &Engine{
		dataDir:   dataDir,
		store:     st,
		limiter:   ratelimit.New(st.DB),
		ui:        ui,
		factories: factories,
		trimCh:    make(chan struct{}, 1),
		conns:     map[int64]connector.Connector{},
		changed:   map[int64]struct{}{},
	}
	e.out = newOutbox(e)
	e.VPN = vpn.NewManager(st, func(status vpn.TunnelStatus) {
		_ = ui.Emit("vpn_tunnel_state", status)
	})
	return e
}

func (e *Engine) Store() *store.Store { return e.store }

func (e *Engine) DataDir() string { return e.dataDir }

func (e *Engine) UICall(method string, params, out any) error { return e.ui.Call(method, params, out) }

// Start loads state and starts every enabled account's connector.
func (e *Engine) Start(ctx context.Context) error {
	e.aiInit()
	if err := e.limiter.Load(ctx); err != nil {
		return fmt.Errorf("ratelimit: %w", err)
	}
	if err := e.out.load(ctx); err != nil {
		return fmt.Errorf("outbox: %w", err)
	}
	mctx, mcancel := context.WithCancel(ctx)
	e.maintMu.Lock()
	e.maintCancel = mcancel
	e.maintRunning.Store(true)
	e.wg.Add(1)
	e.maintMu.Unlock()
	go e.maintenanceLoop(mctx)
	accts, err := e.store.Accounts(ctx)
	if err != nil {
		e.maintMu.Lock()
		e.maintCancel = nil
		e.maintMu.Unlock()
		mcancel()
		e.wg.Wait()
		return err
	}
	go e.out.run(ctx)
	for _, a := range accts {
		if a.Enabled {
			e.startAccount(ctx, a)
		}
	}
	return nil
}

// maintenanceLoop prevents multi-hour SQLCipher WAL bloat, query-plan drift, and Go map retention.
// It also executes async memory.trim requests so IPC never blocks on SQLite checkpoints.
func (e *Engine) maintenanceLoop(ctx context.Context) {
	defer e.wg.Done()
	defer e.maintRunning.Store(false)
	interval := e.maintenanceInterval
	if interval <= 0 {
		interval = 10 * time.Minute
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if e.store != nil {
				mctx, cancel := context.WithTimeout(ctx, 15*time.Second)
				before, after := e.store.Maintain(mctx, false, true)
				cancel()
				if before > after && before >= 1<<20 {
					slog.Info("db maintenance checkpoint", "wal_before_kb", before>>10, "wal_after_kb", after>>10)
				}
			}
			e.compactMemory()
		case <-e.trimCh:
			e.runTrim(ctx)
		}
	}
}

func (e *Engine) runTrim(ctx context.Context) {
	if e.store != nil {
		// Drop idle reader connections first so wal_checkpoint(TRUNCATE) is not blocked by idle readers.
		sctx, scancel := context.WithTimeout(ctx, 500*time.Millisecond)
		e.store.ShrinkMemory(sctx)
		scancel()
		mctx, mcancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		_, _ = e.store.Maintain(mctx, true, false)
		mcancel()
	}
	e.compactMemory()
	if e.OnMemoryTrim != nil {
		hctx, hcancel := context.WithTimeout(ctx, 1*time.Second)
		e.OnMemoryTrim(hctx)
		hcancel()
	}
	debug.FreeOSMemory()
}

func (e *Engine) compactMemory() {
	if e.limiter != nil {
		e.limiter.Compact()
	}
	if e.out != nil {
		e.out.compact()
	}
}

func (e *Engine) startAccount(ctx context.Context, a store.Account) {
	f := e.factories[a.Network]
	if f == nil {
		e.AccountState(a.ID, "error", "this network isn't built yet")
		return
	}
	c, err := f(a, e)
	if err != nil {
		e.AccountState(a.ID, "error", err.Error())
		return
	}
	e.mu.Lock()
	if old := e.conns[a.ID]; old != nil {
		old.Stop()
	}
	e.conns[a.ID] = c
	e.mu.Unlock()
	go func() {
		e.AccountState(a.ID, "connecting", "")
		backoff := 2 * time.Second
		for {
			err := c.Start(ctx)
			if err == nil {
				return
			}
			if !isNetworkError(err) {
				slog.Error("connector start", "account", a.ID, "network", a.Network, "err", err)
				e.AccountState(a.ID, "error", err.Error())
				return
			}
			// No internet right now (VPN switching, Wi-Fi drop): not your problem to fix. Keep
			// retrying quietly, and straight away when the Mac's network comes back.
			slog.Info("waiting for internet", "account", a.ID, "network", a.Network, "err", err)
			e.AccountState(a.ID, "connecting", "Waiting for internet…")
			timer := time.NewTimer(backoff)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			case <-e.networkBack():
				timer.Stop()
			}
			e.mu.Lock()
			still := e.conns[a.ID] == c
			e.mu.Unlock()
			if !still {
				return // account was stopped or restarted meanwhile
			}
			if backoff < time.Minute {
				backoff *= 2
			}
		}
	}()
}

// isNetworkError: the internet (DNS, routing, TLS) failed, not the account.
func isNetworkError(err error) bool {
	s := strings.ToLower(err.Error())
	for _, k := range []string{"no such host", "i/o timeout", "network is unreachable", "connection refused",
		"connection reset", "tls handshake timeout", "no route to host", "context deadline exceeded",
		"dial tcp", "websocket dial", "server misbehaving", "network is down", "host is down"} {
		if strings.Contains(s, k) {
			return true
		}
	}
	return false
}

// networkBack returns a channel that closes the next time the app reports a network change.
func (e *Engine) networkBack() <-chan struct{} {
	e.cmu.Lock()
	defer e.cmu.Unlock()
	if e.netCh == nil {
		e.netCh = make(chan struct{})
	}
	return e.netCh
}

func (e *Engine) signalNetworkBack() {
	e.cmu.Lock()
	if e.netCh != nil {
		close(e.netCh)
	}
	e.netCh = make(chan struct{})
	e.cmu.Unlock()
}

func (e *Engine) stopAccount(id int64) {
	e.mu.Lock()
	c := e.conns[id]
	delete(e.conns, id)
	e.mu.Unlock()
	if c != nil {
		c.Stop()
	}
}

func (e *Engine) connector(accountID int64) connector.Connector {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.conns[accountID]
}

func (e *Engine) StopAll() {
	e.maintMu.Lock()
	cancel := e.maintCancel
	e.maintCancel = nil
	e.maintMu.Unlock()
	if cancel != nil {
		cancel()
	}
	e.wg.Wait()
	e.cmu.Lock()
	if e.flush != nil {
		e.flush.Stop()
		e.flush = nil
		e.firstChanged = time.Time{}
		e.changed = map[int64]struct{}{}
	}
	e.cmu.Unlock()
	e.mu.Lock()
	conns := e.conns
	e.conns = map[int64]connector.Connector{}
	e.mu.Unlock()
	for _, c := range conns {
		c.Stop()
	}
	if e.VPN != nil {
		e.VPN.StopAll()
	}
}

// ---- connector.Sink ----

func (e *Engine) ChatsChanged(ids ...int64) {
	e.cmu.Lock()
	defer e.cmu.Unlock()
	for _, id := range ids {
		e.changed[id] = struct{}{}
	}
	now := time.Now()
	if e.flush == nil {
		e.firstChanged = now
		e.flush = time.AfterFunc(80*time.Millisecond, e.flushChanged)
	} else if now.Sub(e.firstChanged) < 240*time.Millisecond {
		e.flush.Reset(80 * time.Millisecond)
	}
}

// ChatsChangedNow flushes immediately (merging any pending ids) for interactive user actions.
func (e *Engine) ChatsChangedNow(ids ...int64) {
	e.cmu.Lock()
	for _, id := range ids {
		e.changed[id] = struct{}{}
	}
	if e.flush != nil {
		e.flush.Stop()
		e.flush = nil
		e.firstChanged = time.Time{}
	}
	out := make([]int64, 0, len(e.changed))
	for id := range e.changed {
		out = append(out, id)
	}
	e.changed = map[int64]struct{}{}
	e.cmu.Unlock()
	slices.Sort(out)
	_ = e.ui.Emit("chats_changed", map[string]any{"chat_ids": out})
}

func (e *Engine) flushChanged() {
	e.cmu.Lock()
	if e.flush == nil {
		e.cmu.Unlock()
		return
	}
	ids := make([]int64, 0, len(e.changed))
	for id := range e.changed {
		ids = append(ids, id)
	}
	e.changed = map[int64]struct{}{}
	e.flush = nil
	e.firstChanged = time.Time{}
	e.cmu.Unlock()
	slices.Sort(ids)
	_ = e.ui.Emit("chats_changed", map[string]any{"chat_ids": ids})
}

func (e *Engine) Notify(accountID, chatID, messageID int64) {
	_ = e.ui.Emit("notify", map[string]any{"account_id": accountID, "chat_id": chatID, "message_id": messageID})
	if e.aiShouldDraft(accountID) {
		go e.onIncoming(accountID, chatID, messageID)
	} else {
		go e.aiNoteSkipped(accountID, chatID, messageID)
	}
}

func (e *Engine) isConnected(accountID int64) bool {
	e.cmu.Lock()
	defer e.cmu.Unlock()
	s, ok := e.lastState[accountID]
	return !ok || strings.HasPrefix(s, "connected|") // unknown = assume fine (e.g. iMessage)
}

func (e *Engine) AccountState(accountID int64, state, detail string) {
	if state == "error" && isNetworkError(errors.New(detail)) {
		state, detail = "connecting", "Waiting for internet…"
	}
	e.cmu.Lock()
	if e.lastState == nil {
		e.lastState = map[int64]string{}
	}
	key := state + "|" + detail
	same := e.lastState[accountID] == key
	e.lastState[accountID] = key
	e.cmu.Unlock()
	if same {
		return
	}
	slog.Info("account state", "account", accountID, "state", state, "detail", detail)
	if state == "connected" && e.out != nil {
		e.out.wakeAccount(accountID)
	}
	_ = e.store.SetAccountState(context.Background(), accountID, state, detail)
	_ = e.ui.Emit("account_state", map[string]any{"account_id": accountID, "state": state, "detail": detail})
}

func (e *Engine) notice(text string) {
	_ = e.ui.Emit("notice", map[string]any{"text": text})
}

// ---- IPC handlers (UI → core) ----

func decode[T any](raw json.RawMessage) (T, error) {
	var v T
	if len(raw) == 0 {
		return v, nil
	}
	err := json.Unmarshal(raw, &v)
	return v, err
}

func (e *Engine) Handle(method string, params json.RawMessage) (any, error) {
	timeout := 30 * time.Second
	switch method {
	case "chat.send", "self.report", "attachment.open", "mail.attachment", "mail.body", "link.preview", "chat.avatar", "ai.draft":
		timeout = 10 * time.Minute // big videos / slow networks
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	switch method {
	case "ping":
		return "pong", nil

	case "accounts.list":
		return e.store.Accounts(ctx)

	case "accounts.add":
		p, err := decode[struct {
			Network     string `json:"network"`
			RemoteID    string `json:"remote_id"`
			DisplayName string `json:"display_name"`
			Space       string `json:"space"`
		}](params)
		if err != nil {
			return nil, err
		}
		id, err := e.store.UpsertAccount(ctx, p.Network, p.RemoteID, p.DisplayName)
		if err != nil {
			return nil, err
		}
		if p.Space != "" {
			_ = e.store.SetAccountSpace(ctx, id, p.Space)
		}
		a, err := e.store.Account(ctx, id)
		if err != nil {
			return nil, err
		}
		if a.Enabled {
			e.startAccount(context.Background(), a)
		}
		return a, nil

	case "accounts.setSpace":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Space     string `json:"space"`
		}](params)
		if err != nil {
			return nil, err
		}
		return nil, e.store.SetAccountSpace(ctx, p.AccountID, p.Space)

	case "accounts.refresh":
		// Check now: poke the connector, or reconnect it if it can't be poked. A needs-login account
		// is restarted so it re-reads its saved session.
		p, err := decode[struct {
			AccountID int64 `json:"account_id"`
		}](params)
		if err != nil {
			return nil, err
		}
		a, err := e.store.Account(ctx, p.AccountID)
		if err != nil {
			return nil, err
		}
		if !a.Enabled {
			return nil, nil
		}
		if r, ok := e.connector(p.AccountID).(connector.Refresher); ok && a.State != "needs_login" && a.State != "error" {
			r.Refresh()
		} else {
			e.startAccount(context.Background(), a)
		}
		return nil, nil

	case "accounts.setEnabled":
		p, err := decode[struct {
			AccountID int64 `json:"account_id"`
			Enabled   bool  `json:"enabled"`
		}](params)
		if err != nil {
			return nil, err
		}
		if err := e.store.SetAccountEnabled(ctx, p.AccountID, p.Enabled); err != nil {
			return nil, err
		}
		if p.Enabled {
			a, err := e.store.Account(ctx, p.AccountID)
			if err != nil {
				return nil, err
			}
			e.startAccount(context.Background(), a)
		} else {
			e.stopAccount(p.AccountID)
			e.AccountState(p.AccountID, "disconnected", "disabled")
		}
		return nil, nil

	case "chat.send":
		p, err := decode[struct {
			ChatID  int64    `json:"chat_id"`
			Text    string   `json:"text"`
			ReplyTo string   `json:"reply_to"`
			Files   []string `json:"files"`
			// What the app knows about each file: size in pixels, length, a small preview picture.
			Media []connector.Media `json:"media"`
			// Where the send came from (overlay, composer, phone) and whether the pop-up text was
			// changed before sending. Only kept in the AI reply record.
			Surface      string `json:"surface"`
			EditedInCard bool   `json:"edited_in_card"`
			OnlyMe       bool   `json:"only_me"` // refuse unless nobody but you is in the chat (see selfsend.go)
		}](params)
		if err != nil {
			return nil, err
		}
		if p.OnlyMe {
			if err := e.mustBeOnlyMe(ctx, p.ChatID); err != nil {
				return nil, err
			}
		}
		return e.send(withSendSource(ctx, p.Surface, p.EditedInCard), p.ChatID, p.Text, p.ReplyTo, p.Files, p.Media...)

	case "chat.setPrivateReading":
		// Per chat: reading it in Frequency never tells them (no read receipt is sent).
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
			On     bool  `json:"on"`
		}](params)
		if err != nil {
			return nil, err
		}
		v := ""
		if p.On {
			v = "1"
		}
		return nil, e.store.SetSetting(ctx, fmt.Sprintf("noreceipts:%d", p.ChatID), v)

	case "chat.markRead":
		p, err := decode[struct {
			ChatID  int64 `json:"chat_id"`
			Private bool  `json:"private"` // clear the badge here only; they aren't told
		}](params)
		if err != nil {
			return nil, err
		}
		if err := e.store.MarkChatRead(ctx, p.ChatID); err != nil {
			return nil, err
		}
		e.ChatsChangedNow(p.ChatID)
		chat, err := e.store.Chat(ctx, p.ChatID)
		if err != nil {
			return nil, nil
		}
		if !p.Private && e.mayTellRead(ctx, chat) {
			if c := e.connector(chat.AccountID); c != nil {
				go func() { _ = c.MarkRead(context.Background(), chat.RemoteID) }()
			}
		}
		return nil, nil

	case "chats.markAllRead":
		p, err := decode[struct {
			ChatIDs []int64 `json:"chat_ids"`
			Private bool    `json:"private"` // clear the badges here only; people aren't told (mail still is: nobody sees that)
		}](params)
		if err != nil {
			return nil, err
		}
		n, err := e.markAllRead(ctx, p.ChatIDs, p.Private)
		if err != nil {
			return nil, err
		}
		return map[string]any{"marked": n}, nil

	case "chat.setFlags":
		p, err := decode[struct {
			ChatID int64           `json:"chat_id"`
			Flags  store.ChatFlags `json:"flags"`
		}](params)
		if err != nil {
			return nil, err
		}
		if err := e.store.SetChatFlags(ctx, p.ChatID, p.Flags); err != nil {
			return nil, err
		}
		e.syncFlagsToServer(p.ChatID, p.Flags)
		e.ChatsChanged(p.ChatID)
		return nil, nil

	case "message.retry":
		p, err := decode[struct {
			MessageID int64 `json:"message_id"`
		}](params)
		if err != nil {
			return nil, err
		}
		return nil, e.out.retry(ctx, p.MessageID)

	case "network.changed":
		// Your connection changed (VPN on/off, new Wi-Fi): reconnect now instead of waiting out back-off timers.
		e.signalNetworkBack()
		e.mu.Lock()
		conns := make([]connector.Connector, 0, len(e.conns))
		for _, c := range e.conns {
			conns = append(conns, c)
		}
		e.mu.Unlock()
		for _, c := range conns {
			if r, ok := c.(interface{ ResetConnection() }); ok {
				go r.ResetConnection()
			}
		}
		if e.VPN != nil {
			e.VPN.NetworkChanged()
		}
		return nil, nil

	case "message.sendNow":
		p, err := decode[struct {
			MessageID int64 `json:"message_id"`
		}](params)
		if err != nil {
			return nil, err
		}
		if !e.out.sendNow(ctx, p.MessageID) {
			return nil, errors.New("message is not waiting")
		}
		return nil, nil

	case "message.cancel":
		p, err := decode[struct {
			MessageID int64 `json:"message_id"`
		}](params)
		if err != nil {
			return nil, err
		}
		m, err := e.store.Message(ctx, p.MessageID)
		if err != nil {
			return nil, err
		}
		if err := e.out.stop(ctx, p.MessageID); err != nil {
			return nil, err
		}
		slog.Info("message taken back before it was sent", "message", p.MessageID)
		if err := e.store.DeleteUnsent(ctx, p.MessageID); err != nil {
			return nil, err
		}
		_ = os.RemoveAll(filepath.Join(e.dataDir, "attachments", fmt.Sprint(p.MessageID))) // our private copy, never your file
		_, _ = e.store.DB.ExecContext(ctx, `DELETE FROM ai_feedback WHERE chat_id = ? AND sent = ?`, m.ChatID, strings.TrimSpace(m.Body))
		e.ChatsChangedNow(m.ChatID)
		return nil, nil

	case "ratelimit.get":
		return e.rateLimitState(ctx)

	case "ratelimit.set":
		p, err := decode[struct {
			Network string                  `json:"network"`
			Config  ratelimit.NetworkConfig `json:"config"`
		}](params)
		if err != nil {
			return nil, err
		}
		return nil, e.limiter.SetConfig(ctx, p.Network, p.Config)

	case "settings.get":
		p, err := decode[struct {
			Key string `json:"key"`
		}](params)
		if err != nil {
			return nil, err
		}
		v, _, err := e.store.Setting(ctx, p.Key)
		return v, err

	case "whatsapp.rejectCall":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			FromJID   string `json:"from_jid"`
			CallID    string `json:"call_id"`
		}](params)
		if err != nil {
			return nil, err
		}
		if c, ok := e.connector(p.AccountID).(interface {
			RejectCall(context.Context, string, string) error
		}); ok {
			return nil, c.RejectCall(ctx, p.FromJID, p.CallID)
		}
		return nil, errors.New("WhatsApp account isn't connected")

	case "settings.set":
		p, err := decode[struct {
			Key   string `json:"key"`
			Value string `json:"value"`
		}](params)
		if err != nil {
			return nil, err
		}
		if err := e.store.SetSetting(ctx, p.Key, p.Value); err != nil {
			return nil, err
		}
		switch p.Key {
		case "ai.config":
			e.aiInvalidate()
		case "ai.persona":
			e.aiInvalidatePersona()
		}
		return nil, nil

	case "memory.trim":
		nowNS := time.Now().UnixNano()
		prev := e.lastTrim.Load()
		if prev != 0 && nowNS-prev < int64(5*time.Second) {
			return nil, nil
		}
		if !e.lastTrim.CompareAndSwap(prev, nowNS) {
			return nil, nil
		}
		if e.maintRunning.Load() && e.trimCh != nil {
			select {
			case e.trimCh <- struct{}{}:
			default:
			}
			return nil, nil
		}
		e.runTrim(ctx)
		return nil, nil
	}
	if res, ok, err := e.handleMail(ctx, method, params); ok {
		return res, err
	}
	if res, ok, err := e.handleChatExtras(ctx, method, params); ok {
		return res, err
	}
	if res, ok, err := e.handleSelf(ctx, method, params); ok {
		return res, err
	}
	if res, ok, err := e.handleFanvue(ctx, method, params); ok {
		return res, err
	}
	if res, ok, err := e.handleAI(ctx, method, params); ok {
		return res, err
	}
	if res, ok, err := e.handleVPN(ctx, method, params); ok {
		return res, err
	}
	return nil, fmt.Errorf("unknown method %q", method)
}

// send records the message (visible immediately), reserves a rate-limit slot and queues it.
func (e *Engine) send(ctx context.Context, chatID int64, text, replyTo string, files []string, media ...connector.Media) (any, error) {
	chat, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return nil, fmt.Errorf("chat %d: %w", chatID, err)
	}
	acct, err := e.store.Account(ctx, chat.AccountID)
	if err != nil {
		return nil, err
	}
	// Check the files before anything shows as sent: a file that can't be read must never turn into
	// a message without it.
	for _, f := range files {
		if err := readableFile(f); err != nil {
			slog.Warn("file can't be sent", "network", acct.Network, "err", err)
			return nil, err
		}
	}
	// WhatsApp and Telegram messages hold one file each: the rest follow as their own messages.
	if len(files) > 1 && (acct.Network == "whatsapp" || acct.Network == "telegram") {
		var first any
		for i := range files {
			t, r := "", ""
			if i == 0 {
				t, r = text, replyTo
			}
			res, err := e.send(ctx, chatID, t, r, files[i:i+1], mediaFor(files[i], media)...)
			if err != nil {
				return first, err
			}
			if i == 0 {
				first = res
			}
		}
		return first, nil
	}
	actions := []ratelimit.Action{ratelimit.Message}
	if !chat.HasContacted && chat.Kind == "dm" {
		actions = append(actions, ratelimit.NewContact)
	}
	if len(files) > 0 {
		actions = append(actions, ratelimit.Media)
	}
	at, pendingRL := e.limiter.ReserveDeferred(ratelimit.Request{
		AccountID: acct.ID, Network: acct.Network, ChatID: chat.ID,
		IsGroup: chat.Kind == "group", Actions: actions,
	})
	rateEvents := make([]store.RateLimitEvent, len(pendingRL))
	for i, ev := range pendingRL {
		rateEvents[i] = store.RateLimitEvent{AccountID: ev.AccountID, Bucket: ev.Bucket, TS: ev.TS}
	}
	now := time.Now()
	status, queuedUntil := "sending", int64(0)
	if at.Sub(now) > 250*time.Millisecond {
		status, queuedUntil = "queued", at.UnixMilli()
	}
	kind := "text"
	if len(files) > 0 {
		kind = kindForFile(files[0]) // with or without a caption: "text" hides the picture in the chat
	}
	if len(files) == 0 {
		outItem := store.OutboxItem{AccountID: acct.ID, NotBefore: at.UnixMilli(), Payload: "{}"}
		ts := e.sendTime(now)
		msg := store.Message{
			ChatID: chat.ID, IsFromMe: true, TS: ts, Kind: kind,
			Body: text, ReplyTo: replyTo, Status: status,
		}
		id, err := e.store.InsertOutgoingMessage(ctx, msg, queuedUntil, true, &outItem, rateEvents...)
		if err != nil {
			return nil, err
		}
		if queuedUntil == 0 {
			msg.ID = id
			msgCopy := msg
			outItem.Msg = &msgCopy
		}
		outItem.MessageID = id
		outItem.ChatRemoteID = chat.RemoteID
		e.out.enqueueLoaded(outItem)
		e.ChatsChangedNow(chat.ID)
		e.recordSendAI(ctx, chat, acct.Network, id, text)
		return map[string]any{"message_id": id, "queued_until": queuedUntil}, nil
	}
	ts := e.sendTime(now)
	id, err := e.store.InsertOutgoingMessage(ctx, store.Message{
		ChatID: chat.ID, IsFromMe: true, TS: ts, Kind: kind,
		Body: text, ReplyTo: replyTo, Status: status,
	}, queuedUntil, true, nil, rateEvents...)
	if err != nil {
		return nil, err
	}
	// Keep our own copy of each file (shown in the bubble, and still there if you move the original).
	files, err = e.keepFiles(ctx, id, files, media)
	if err != nil {
		slog.Warn("file couldn't be copied for sending", "network", acct.Network, "message", id, "err", err)
		_ = e.store.DeleteUnsent(ctx, id)
		_ = os.RemoveAll(filepath.Join(e.dataDir, "attachments", fmt.Sprint(id)))
		return nil, err
	}
	payload, _ := json.Marshal(connector.Outgoing{Files: files})
	if err := e.out.put(ctx, store.OutboxItem{MessageID: id, AccountID: acct.ID, NotBefore: at.UnixMilli(), Payload: string(payload)}); err != nil {
		_ = e.store.DeleteUnsent(ctx, id)
		return nil, err
	}
	e.ChatsChangedNow(chat.ID)
	e.recordSendAI(ctx, chat, acct.Network, id, text)
	return map[string]any{"message_id": id, "queued_until": queuedUntil}, nil
}

func (e *Engine) recordSendAI(ctx context.Context, chat store.Chat, network string, id int64, text string) {
	trimmed := strings.TrimSpace(text)
	if trimmed != "" && contains(e.aiConfig(ctx).Networks, network) {
		surface, edited := sendSource(ctx)
		e.aiRecordSent(ctx, chatInfoForAI{ID: chat.ID, Network: network, Title: chat.Title, IsGroup: chat.Kind == "group"},
			trimmed, id, surface, edited)
	}
	if e.recordAIFeedback(ctx, chat.ID, network, trimmed) {
		_, _ = e.store.DB.ExecContext(ctx, `DELETE FROM ai_drafts WHERE chat_id = ?`, chat.ID)
	}
}

// sendTime is a message's own time, never shared by two messages: Signal tells your messages apart by it.
func (e *Engine) sendTime(now time.Time) int64 {
	for {
		last := e.lastSend.Load()
		ts := max(now.UnixMilli(), last+1)
		if e.lastSend.CompareAndSwap(last, ts) {
			return ts
		}
	}
}

func readableFile(path string) error {
	name := filepath.Base(path)
	f, err := os.Open(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return &connector.PlainError{Plain: name + " isn't there any more, so it wasn't sent. Attach it again.", Err: err}
	case errors.Is(err, os.ErrPermission):
		return &connector.PlainError{Plain: "macOS doesn't let Frequency read " + name + ", so it wasn't sent. Drag the file in from Finder.", Err: err}
	case err != nil:
		return &connector.PlainError{Plain: name + " couldn't be read, so it wasn't sent.", Err: err}
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return &connector.PlainError{Plain: name + " couldn't be read, so it wasn't sent.", Err: err}
	}
	if st.IsDir() {
		return &connector.PlainError{Plain: name + " is a folder. Right-click it in Finder, choose Compress, and send the .zip."}
	}
	if st.Size() == 0 {
		return &connector.PlainError{Plain: name + " is empty (0 bytes), so it wasn't sent."}
	}
	return nil
}

func mediaFor(path string, media []connector.Media) []connector.Media {
	for _, m := range media {
		if m.Path == path {
			return []connector.Media{m}
		}
	}
	return nil
}

func ptr[T any](v T) *T { return &v }

type networkLimits struct {
	Network string                      `json:"network"`
	Config  ratelimit.NetworkConfig     `json:"config"`
	Rules   []ratelimit.Rule            `json:"rules"` // effective (after preset)
	Base    []ratelimit.Rule            `json:"base"`  // Safe preset
	Usage   map[int64][]ratelimit.Usage `json:"usage"` // per account
}

func (e *Engine) rateLimitState(ctx context.Context) ([]networkLimits, error) {
	accts, err := e.store.Accounts(ctx)
	if err != nil {
		return nil, err
	}
	order := []string{"whatsapp", "signal", "telegram", "instagram", "messenger", "linkedin", "fanvue", "imessage", "gmail", "imap"}
	var out []networkLimits
	for _, n := range order {
		nl := networkLimits{
			Network: n,
			Config:  e.limiter.Config(n),
			Rules:   e.limiter.EffectiveRules(n),
			Base:    ratelimit.DefaultRules[n],
			Usage:   map[int64][]ratelimit.Usage{},
		}
		for _, a := range accts {
			if a.Network == n {
				nl.Usage[a.ID] = e.limiter.Usage(a.ID, n)
			}
		}
		out = append(out, nl)
	}
	return out, nil
}

// Limiter exposes the limiter to connectors that throttle background work (backfill, reloads).
func (e *Engine) Limiter() *ratelimit.Limiter { return e.limiter }

func kindForFile(path string) string {
	if mailfmt.IsGIF(path) {
		return "gif"
	}
	mt := mailfmt.MimeFor(path)
	switch {
	case strings.HasPrefix(mt, "image/"):
		return "image"
	case strings.HasPrefix(mt, "video/"):
		return "video"
	case strings.HasPrefix(mt, "audio/"):
		return "audio"
	}
	return "file"
}

// keepFiles copies outgoing attachments into the private cache and records them on the message.
func (e *Engine) keepFiles(ctx context.Context, messageID int64, files []string, media []connector.Media) ([]string, error) {
	out := make([]string, 0, len(files))
	for _, f := range files {
		name := filepath.Base(f)
		p, err := mailfmt.CopyFile(e.dataDir, messageID, name, f)
		if errors.Is(err, syscall.ENOSPC) {
			return nil, &connector.PlainError{Plain: "Your Mac's disk is full, so " + name + " wasn't sent.", Err: err}
		} else if err != nil {
			return nil, &connector.PlainError{Plain: name + " couldn't be read, so it wasn't sent.", Err: err}
		}
		var m connector.Media
		if found := mediaFor(f, media); len(found) > 0 {
			m = found[0]
		}
		var thumb any
		if m.Thumb != "" {
			if t, err := mailfmt.CopyFile(e.dataDir, messageID, "preview.jpg", m.Thumb); err == nil {
				thumb = t
			}
		}
		st, err := os.Stat(p)
		if err != nil {
			return nil, err
		}
		if _, err = e.store.DB.ExecContext(ctx, `INSERT INTO attachments (message_id, mime, name, size, width, height, duration_ms, local_path, thumb_path)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`, messageID, mailfmt.MimeFor(f), name, st.Size(), m.Width, m.Height, m.DurationMS, p, thumb); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, nil
}

// sentMedia reads back what keepFiles stored, in the order of files.
func (e *Engine) sentMedia(ctx context.Context, messageID int64, files []string) []connector.Media {
	known := map[string]connector.Media{}
	rows, err := e.store.DB.QueryContext(ctx, `SELECT COALESCE(local_path, ''), mime, width, height, duration_ms, COALESCE(thumb_path, '') FROM attachments WHERE message_id = ?`, messageID)
	if err == nil {
		defer rows.Close()
		for rows.Next() {
			var m connector.Media
			if rows.Scan(&m.Path, &m.Mime, &m.Width, &m.Height, &m.DurationMS, &m.Thumb) == nil {
				known[m.Path] = m
			}
		}
	}
	out := make([]connector.Media, len(files))
	for i, f := range files {
		m, ok := known[f]
		if !ok {
			m = connector.Media{Path: f}
		}
		if m.Mime == "" || m.Mime == "application/octet-stream" {
			m.Mime = mailfmt.MimeFor(f)
		}
		out[i] = m
	}
	return out
}

// keptFiles lists the private copies of a message's files, for Try Again.
func (e *Engine) keptFiles(ctx context.Context, messageID int64) ([]string, error) {
	rows, err := e.store.DB.QueryContext(ctx, `SELECT COALESCE(local_path, ''), name FROM attachments WHERE message_id = ? ORDER BY id`, messageID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var path, name string
		if err := rows.Scan(&path, &name); err != nil {
			return nil, err
		}
		if _, err := os.Stat(path); path == "" || err != nil {
			return nil, fmt.Errorf("%s isn't on this Mac any more. Attach it again and send it.", name)
		}
		out = append(out, path)
	}
	return out, rows.Err()
}

// Typing shows "typing…" in the app for a few seconds (connectors call it through a type check,
// so networks without typing events need nothing).
func (e *Engine) Typing(chatID int64, name string, on bool) {
	if chatID <= 0 {
		return
	}
	_ = e.ui.Emit("typing", map[string]any{"chat_id": chatID, "name": name, "on": on})
}

// WhatsAppCall notifies the UI of a live incoming WhatsApp call so it can be answered or declined.
func (e *Engine) WhatsAppCall(accountID, chatID int64, callID, fromJID, callerName, phone string, isVideo, isGroup bool) {
	_ = e.ui.Emit("whatsapp_call", map[string]any{
		"account_id":  accountID,
		"chat_id":     chatID,
		"call_id":     callID,
		"from_jid":    fromJID,
		"caller_name": callerName,
		"phone":       phone,
		"is_video":    isVideo,
		"is_group":    isGroup,
	})
}

// WhatsAppCallEnded dismisses the live incoming call banner when the call ends or is answered elsewhere.
func (e *Engine) WhatsAppCallEnded(callID string) {
	if callID == "" {
		return
	}
	_ = e.ui.Emit("whatsapp_call_end", map[string]any{"call_id": callID})
}
