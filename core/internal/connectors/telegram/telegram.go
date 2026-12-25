// Package telegram uses Telegram's official MTProto API (gotd) with your own api_id/api_hash
// from my.telegram.org. Sign-in is by QR code ("Link Desktop Device"); 2-step passwords supported.
// The session lives in the encrypted state database.
package telegram

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gotd/td/session"
	gotd "github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/auth/qrlogin"
	"github.com/gotd/td/telegram/downloader"
	"github.com/gotd/td/telegram/message"
	"github.com/gotd/td/telegram/message/styling"
	"github.com/gotd/td/telegram/updates"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"

	"frequency/core/internal/audio"
	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

const settingApp = "telegram.app"

type App struct {
	ID   int    `json:"api_id"`
	Hash string `json:"api_hash"`
}

func LoadApp(ctx context.Context, st *store.Store) (App, error) {
	var a App
	v, ok, err := st.Setting(ctx, settingApp)
	if err != nil || !ok {
		return a, errors.New("add your Telegram api_id and api_hash first (from my.telegram.org)")
	}
	err = json.Unmarshal([]byte(v), &a)
	return a, err
}

func SaveApp(ctx context.Context, st *store.Store, a App) error {
	a.Hash = strings.TrimSpace(a.Hash)
	if a.ID <= 0 || len(a.Hash) != 32 {
		return errors.New("api_id is a number and api_hash is 32 characters — copy both from my.telegram.org → API development tools")
	}
	b, _ := json.Marshal(a)
	return st.SetSetting(ctx, settingApp, string(b))
}

var device = gotd.DeviceConfig{DeviceModel: "MacBook", SystemVersion: "macOS", AppVersion: "1.0", SystemLangCode: "en", LangCode: "en"}

type Hub struct {
	st      *store.Store
	stateDB *sql.DB
	once    sync.Once
	// AskPassword is set by the engine: shows a password field in the app and waits for it.
	AskPassword func(ctx context.Context) (string, error)
}

func NewHub(st *store.Store, stateDB *sql.DB) *Hub { return &Hub{st: st, stateDB: stateDB} }

func (h *Hub) init() {
	h.once.Do(func() {
		_, _ = h.stateDB.Exec(`CREATE TABLE IF NOT EXISTS tg_sessions (user_id INTEGER PRIMARY KEY, data BLOB NOT NULL)`)
		_, _ = h.stateDB.Exec(`CREATE TABLE IF NOT EXISTS tg_peers (owner INTEGER NOT NULL, peer TEXT NOT NULL, access_hash INTEGER NOT NULL, PRIMARY KEY (owner, peer))`)
	})
}

// dbSession stores the MTProto session in the encrypted state DB.
type dbSession struct {
	h      *Hub
	userID int64
	mem    []byte // before we know the user id (during linking)
}

func (s *dbSession) LoadSession(ctx context.Context) ([]byte, error) {
	if s.userID == 0 {
		if s.mem == nil {
			return nil, session.ErrNotFound
		}
		return s.mem, nil
	}
	var b []byte
	err := s.h.stateDB.QueryRowContext(ctx, `SELECT data FROM tg_sessions WHERE user_id = ?`, s.userID).Scan(&b)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, session.ErrNotFound
	}
	return b, err
}

func (s *dbSession) StoreSession(ctx context.Context, b []byte) error {
	if s.userID == 0 {
		s.mem = append([]byte(nil), b...)
		return nil
	}
	_, err := s.h.stateDB.ExecContext(ctx, `INSERT INTO tg_sessions (user_id, data) VALUES (?, ?) ON CONFLICT (user_id) DO UPDATE SET data = excluded.data`, s.userID, b)
	return err
}

// Link shows a tg://login QR to scan from Telegram (Settings → Devices → Link Desktop Device).
func (h *Hub) Link(ctx context.Context, onQR func(code string)) (string, string, error) {
	h.init()
	app, err := LoadApp(ctx, h.st)
	if err != nil {
		return "", "", err
	}
	sess := &dbSession{h: h}
	d := tg.NewUpdateDispatcher()
	loggedIn := qrlogin.OnLoginToken(d)
	client := gotd.NewClient(app.ID, app.Hash, gotd.Options{SessionStorage: sess, UpdateHandler: d, Device: device})
	var remoteID, name string
	err = client.Run(ctx, func(ctx context.Context) error {
		qr := qrlogin.NewQR(client.API(), app.ID, app.Hash, qrlogin.Options{
			Migrate:  client.MigrateTo,
			Password: func(ctx context.Context) (string, error) {
				if h.AskPassword == nil {
					return "", errors.New("two-step password needed")
				}
				return h.AskPassword(ctx)
			},
		})
		if _, err := qr.Auth(ctx, loggedIn, func(ctx context.Context, t qrlogin.Token) error {
			onQR(t.URL())
			return nil
		}); err != nil {
			return err
		}
		self, err := client.Self(ctx)
		if err != nil {
			return err
		}
		remoteID = strconv.FormatInt(self.ID, 10)
		name = strings.TrimSpace(self.FirstName + " " + self.LastName)
		if name == "" {
			name = "Telegram"
		}
		// Persist the session under the account's user id.
		sess.userID = self.ID
		return sess.StoreSession(ctx, sess.mem)
	})
	if err != nil {
		return "", "", fmt.Errorf("Telegram sign-in: %w", err)
	}
	return remoteID, name, nil
}

// ---- connector ----

func Factory(hub *Hub) func(store.Account, connector.Sink) (connector.Connector, error) {
	return func(a store.Account, s connector.Sink) (connector.Connector, error) {
		uid, err := strconv.ParseInt(a.RemoteID, 10, 64)
		if err != nil {
			return nil, err
		}
		return &Connector{acct: a, sink: s, hub: hub, uid: uid, peers: map[string]int64{}}, nil
	}
}

type Connector struct {
	acct store.Account
	sink connector.Sink
	hub  *Hub
	uid  int64

	mu    sync.Mutex
	api   *tg.Client
	peers map[string]int64
	found map[string]store.ChatInfo // last "search all of Telegram" results, by chat key
	stop  context.CancelFunc
}

func (t *Connector) Network() string { return "telegram" }

func (t *Connector) Start(ctx context.Context) error {
	t.hub.init()
	app, err := LoadApp(ctx, t.sink.Store())
	if err != nil {
		t.sink.AccountState(t.acct.ID, "needs_login", err.Error())
		return nil
	}
	var n int
	_ = t.hub.stateDB.QueryRowContext(ctx, `SELECT count(*) FROM tg_sessions WHERE user_id = ?`, t.uid).Scan(&n)
	if n == 0 {
		t.sink.AccountState(t.acct.ID, "needs_login", "Link Telegram again (Settings → Accounts)")
		return nil
	}
	rctx, cancel := context.WithCancel(context.Background())
	t.stop = cancel
	go t.run(rctx, app)
	return nil
}

func (t *Connector) Stop() {
	if t.stop != nil {
		t.stop()
	}
}

func (t *Connector) run(ctx context.Context, app App) {
	backoff := 2 * time.Second
	for ctx.Err() == nil {
		d := tg.NewUpdateDispatcher()
		t.handlers(&d)
		gaps := updates.New(updates.Config{Handler: d})
		client := gotd.NewClient(app.ID, app.Hash, gotd.Options{
			SessionStorage: &dbSession{h: t.hub, userID: t.uid},
			UpdateHandler:  gaps,
			Device:         device,
		})
		err := client.Run(ctx, func(ctx context.Context) error {
			status, err := client.Auth().Status(ctx)
			if err != nil {
				return err
			}
			if !status.Authorized {
				t.sink.AccountState(t.acct.ID, "needs_login", "Telegram signed this device out — link again in Settings")
				<-ctx.Done()
				return nil
			}
			t.mu.Lock()
			t.api = client.API()
			t.mu.Unlock()
			backoff = 2 * time.Second
			return gaps.Run(ctx, client.API(), t.uid, updates.AuthOptions{OnStart: func(ctx context.Context) {
				t.sink.AccountState(t.acct.ID, "connected", "")
				go t.importDialogs(ctx)
			}})
		})
		if ctx.Err() != nil {
			return
		}
		slog.Warn("telegram disconnected", "account", t.acct.ID, "err", err)
		t.sink.AccountState(t.acct.ID, "connecting", "Reconnecting…")
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, 2*time.Minute)
	}
}

func (t *Connector) client() *tg.Client {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.api
}

func (t *Connector) handlers(d *tg.UpdateDispatcher) {
	d.OnNewMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateNewMessage) error {
		t.remember(ctx, e)
		if m, ok := u.Message.(*tg.Message); ok {
			t.ingest(ctx, m, e, true)
		}
		return nil
	})
	d.OnNewChannelMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateNewChannelMessage) error {
		t.remember(ctx, e)
		if m, ok := u.Message.(*tg.Message); ok {
			t.ingest(ctx, m, e, true)
		}
		return nil
	})
	edit := func(ctx context.Context, msg tg.MessageClass) {
		m, ok := msg.(*tg.Message)
		if !ok {
			return
		}
		chatID := t.chatIDFor(ctx, m.PeerID)
		if chatID > 0 {
			_, _ = t.sink.Store().DB.ExecContext(ctx, `UPDATE messages SET body = ?, edited_ts = ? WHERE chat_id = ? AND remote_id = ?`,
				m.Message, int64(m.EditDate)*1000, chatID, strconv.Itoa(m.ID))
			t.sink.ChatsChanged(chatID)
		}
	}
	d.OnEditMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateEditMessage) error { edit(ctx, u.Message); return nil })
	d.OnEditChannelMessage(func(ctx context.Context, e tg.Entities, u *tg.UpdateEditChannelMessage) error {
		edit(ctx, u.Message)
		return nil
	})
	// Deleted for everyone: show "This message was deleted", like the Telegram app does for you.
	del := func(ctx context.Context, channel bool, channelID int64, ids []int) {
		st := t.sink.Store()
		changed := map[int64]bool{}
		for _, id := range ids {
			q := `SELECT m.id, m.chat_id FROM messages m JOIN chats c ON c.id = m.chat_id
			      WHERE c.account_id = ? AND m.remote_id = ? AND c.remote_id NOT LIKE 'ch%'`
			args := []any{t.acct.ID, strconv.Itoa(id)}
			if channel {
				q = `SELECT m.id, m.chat_id FROM messages m JOIN chats c ON c.id = m.chat_id
				     WHERE c.account_id = ? AND m.remote_id = ? AND c.remote_id = ?`
				args = append(args, "ch"+strconv.FormatInt(channelID, 10))
			}
			var mid, cid int64
			if st.DB.QueryRowContext(ctx, q, args...).Scan(&mid, &cid) == nil {
				_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET deleted = 1, body = '' WHERE id = ?`, mid)
				changed[cid] = true
			}
		}
		for cid := range changed {
			t.sink.ChatsChanged(cid)
		}
	}
	d.OnDeleteMessages(func(ctx context.Context, e tg.Entities, u *tg.UpdateDeleteMessages) error {
		del(ctx, false, 0, u.Messages)
		return nil
	})
	d.OnDeleteChannelMessages(func(ctx context.Context, e tg.Entities, u *tg.UpdateDeleteChannelMessages) error {
		del(ctx, true, u.ChannelID, u.Messages)
		return nil
	})
	typing := func(ctx context.Context, peer tg.PeerClass, name string, action tg.SendMessageActionClass) {
		t2, ok := t.sink.(interface{ Typing(int64, string, bool) })
		if !ok {
			return
		}
		_, cancel := action.(*tg.SendMessageCancelAction)
		t2.Typing(t.chatIDFor(ctx, peer), name, !cancel)
	}
	d.OnUserTyping(func(ctx context.Context, e tg.Entities, u *tg.UpdateUserTyping) error {
		typing(ctx, &tg.PeerUser{UserID: u.UserID}, userName(e.Users[u.UserID]), u.Action)
		return nil
	})
	d.OnChatUserTyping(func(ctx context.Context, e tg.Entities, u *tg.UpdateChatUserTyping) error {
		name := ""
		if pu, ok := u.FromID.(*tg.PeerUser); ok {
			name = userName(e.Users[pu.UserID])
		}
		typing(ctx, &tg.PeerChat{ChatID: u.ChatID}, name, u.Action)
		return nil
	})
	d.OnReadHistoryOutbox(func(ctx context.Context, e tg.Entities, u *tg.UpdateReadHistoryOutbox) error {
		if chatID := t.chatIDFor(ctx, u.Peer); chatID > 0 {
			_, _ = t.sink.Store().DB.ExecContext(ctx, `UPDATE messages SET status = 'read' WHERE chat_id = ? AND is_from_me = 1 AND CAST(remote_id AS INTEGER) <= ?`, chatID, u.MaxID)
			t.sink.ChatsChanged(chatID)
		}
		return nil
	})
	d.OnReadHistoryInbox(func(ctx context.Context, e tg.Entities, u *tg.UpdateReadHistoryInbox) error {
		if u.StillUnreadCount == 0 {
			if chatID := t.chatIDFor(ctx, u.Peer); chatID > 0 {
				_ = t.sink.Store().MarkChatRead(ctx, chatID)
				t.sink.ChatsChanged(chatID)
			}
		}
		return nil
	})
}

// ---- peers ----

func peerKey(p tg.PeerClass) string {
	switch v := p.(type) {
	case *tg.PeerUser:
		return "u" + strconv.FormatInt(v.UserID, 10)
	case *tg.PeerChat:
		return "c" + strconv.FormatInt(v.ChatID, 10)
	case *tg.PeerChannel:
		return "ch" + strconv.FormatInt(v.ChannelID, 10)
	}
	return ""
}

func (t *Connector) remember(ctx context.Context, e tg.Entities) {
	if len(e.Users) == 0 && len(e.Channels) == 0 {
		return
	}
	type peerEntry struct {
		key  string
		hash int64
	}
	var dirty []peerEntry
	t.mu.Lock()
	if t.peers == nil {
		t.peers = map[string]int64{}
	}
	for id, u := range e.Users {
		// Telegram also sends cut-down ("min") users, e.g. someone who wrote in a shared group.
		// Their key can't be used to message them, so it must never replace the real one.
		if u == nil || u.Min || u.AccessHash == 0 {
			continue
		}
		k := "u" + strconv.FormatInt(id, 10)
		if h, ok := t.peers[k]; !ok || h != u.AccessHash {
			t.peers[k] = u.AccessHash
			dirty = append(dirty, peerEntry{k, u.AccessHash})
		}
	}
	for id, c := range e.Channels {
		if c == nil || c.Min || c.AccessHash == 0 {
			continue
		}
		k := "ch" + strconv.FormatInt(id, 10)
		if h, ok := t.peers[k]; !ok || h != c.AccessHash {
			t.peers[k] = c.AccessHash
			dirty = append(dirty, peerEntry{k, c.AccessHash})
		}
	}
	t.mu.Unlock()
	if len(dirty) == 0 {
		return
	}
	db := t.hub.stateDB
	if len(dirty) == 1 {
		_, _ = db.ExecContext(ctx, `INSERT INTO tg_peers (owner, peer, access_hash) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET access_hash = excluded.access_hash`, t.uid, dirty[0].key, dirty[0].hash)
		return
	}
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return
	}
	for _, p := range dirty {
		_, _ = tx.ExecContext(ctx, `INSERT INTO tg_peers (owner, peer, access_hash) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET access_hash = excluded.access_hash`, t.uid, p.key, p.hash)
	}
	_ = tx.Commit()
}

func (t *Connector) inputPeer(ctx context.Context, key string) (tg.InputPeerClass, error) {
	var hash int64
	if !strings.HasPrefix(key, "c") || strings.HasPrefix(key, "ch") {
		if err := t.hub.stateDB.QueryRowContext(ctx, `SELECT access_hash FROM tg_peers WHERE owner = ? AND peer = ?`, t.uid, key).Scan(&hash); err != nil {
			return nil, fmt.Errorf("unknown Telegram chat %s", key)
		}
	}
	switch {
	case strings.HasPrefix(key, "ch"):
		id, _ := strconv.ParseInt(key[2:], 10, 64)
		return &tg.InputPeerChannel{ChannelID: id, AccessHash: hash}, nil
	case strings.HasPrefix(key, "c"):
		id, _ := strconv.ParseInt(key[1:], 10, 64)
		return &tg.InputPeerChat{ChatID: id}, nil
	case strings.HasPrefix(key, "u"):
		id, _ := strconv.ParseInt(key[1:], 10, 64)
		return &tg.InputPeerUser{UserID: id, AccessHash: hash}, nil
	}
	return nil, errors.New("bad chat id")
}

func userName(u *tg.User) string {
	if u == nil {
		return ""
	}
	n := strings.TrimSpace(u.FirstName + " " + u.LastName)
	if n == "" && u.Username != "" {
		n = "@" + u.Username
	}
	return n
}

func (t *Connector) chatInfo(p tg.PeerClass, e tg.Entities) store.ChatInfo {
	ci := store.ChatInfo{RemoteID: peerKey(p), Kind: "dm"}
	switch v := p.(type) {
	case *tg.PeerUser:
		ci.Title = userName(e.Users[v.UserID])
	case *tg.PeerChat:
		ci.Kind = "group"
		if c := e.Chats[v.ChatID]; c != nil {
			ci.Title = c.Title
		}
	case *tg.PeerChannel:
		ci.Kind = "channel"
		if c := e.Channels[v.ChannelID]; c != nil {
			ci.Title = c.Title
			if c.Megagroup {
				ci.Kind = "group"
			}
		}
	}
	return ci
}

func (t *Connector) chatIDFor(ctx context.Context, p tg.PeerClass) int64 {
	var id int64
	_ = t.sink.Store().DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ?`, t.acct.ID, peerKey(p)).Scan(&id)
	return id
}

// ---- messages ----

type fileRef struct {
	Kind  string `json:"k"` // photo | doc
	ID    int64  `json:"id"`
	Hash  int64  `json:"h"`
	Ref   []byte `json:"r"`
	Thumb string `json:"t,omitempty"`
	Voice bool   `json:"v,omitempty"`
}

func (t *Connector) ingest(ctx context.Context, m *tg.Message, e tg.Entities, live bool) int64 {
	st := t.sink.Store()
	chatID, err := st.UpsertChat(ctx, t.acct.ID, t.chatInfo(m.PeerID, e))
	if err != nil {
		return 0
	}
	fromMe := m.Out
	sender, senderName := "", ""
	if from, ok := m.FromID.(*tg.PeerUser); ok {
		sender = "u" + strconv.FormatInt(from.UserID, 10)
		senderName = userName(e.Users[from.UserID])
	} else if pu, ok := m.PeerID.(*tg.PeerUser); ok && !fromMe {
		sender = "u" + strconv.FormatInt(pu.UserID, 10)
		senderName = userName(e.Users[pu.UserID])
	}
	if fromMe {
		senderName = ""
	}
	kind := "text"
	var att *struct {
		mime, name string
		size       int64
		ref        fileRef
	}
	switch md := m.Media.(type) {
	case *tg.MessageMediaPhoto:
		if p, ok := md.Photo.(*tg.Photo); ok {
			kind = "image"
			att = &struct {
				mime, name string
				size       int64
				ref        fileRef
			}{"image/jpeg", "photo.jpg", 0, fileRef{Kind: "photo", ID: p.ID, Hash: p.AccessHash, Ref: p.FileReference, Thumb: largestSize(p)}}
		}
	case *tg.MessageMediaDocument:
		if doc, ok := md.Document.(*tg.Document); ok {
			name, k, voice := "file", "file", false
			for _, a := range doc.Attributes {
				switch v := a.(type) {
				case *tg.DocumentAttributeFilename:
					name = v.FileName
				case *tg.DocumentAttributeAudio:
					k, voice = "audio", v.Voice
				case *tg.DocumentAttributeVideo:
					if k != "gif" {
						k = "video"
					}
				case *tg.DocumentAttributeAnimated:
					k = "gif"
				case *tg.DocumentAttributeSticker:
					k = "sticker"
				}
			}
			if name == "file" {
				name = k + mailfmt.ExtFor(doc.MimeType)
			}
			kind = k
			att = &struct {
				mime, name string
				size       int64
				ref        fileRef
			}{doc.MimeType, name, doc.Size, fileRef{Kind: "doc", ID: doc.ID, Hash: doc.AccessHash, Ref: doc.FileReference, Voice: voice}}
		}
	}
	if m.Message == "" && att == nil {
		return chatID // service messages, polls…
	}
	replyTo := ""
	if rh, ok := m.ReplyTo.(*tg.MessageReplyHeader); ok && rh.ReplyToMsgID != 0 {
		replyTo = strconv.Itoa(rh.ReplyToMsgID)
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{
		ChatID: chatID, RemoteID: strconv.Itoa(m.ID), SenderID: sender, SenderName: senderName, IsFromMe: fromMe,
		TS: int64(m.Date) * 1000, Kind: kind, Body: m.Message, ReplyTo: replyTo,
	})
	if err != nil || !inserted {
		return chatID
	}
	if att != nil {
		ref, _ := json.Marshal(att.ref)
		_, _ = st.DB.ExecContext(ctx, `INSERT INTO attachments (message_id, mime, name, size, remote_ref) VALUES (?, ?, ?, ?, ?)`,
			id, att.mime, att.name, att.size, base64.StdEncoding.EncodeToString(ref))
	}
	t.sink.ChatsChanged(chatID)
	if live && !fromMe {
		t.sink.Notify(t.acct.ID, chatID, id)
	}
	return chatID
}

func largestSize(p *tg.Photo) string {
	best, area := "x", 0
	for _, s := range p.Sizes {
		if ps, ok := s.(*tg.PhotoSize); ok && ps.W*ps.H > area && ps.W <= 1600 {
			best, area = ps.Type, ps.W*ps.H
		}
	}
	return best
}

// importDialogs brings in your recent chats once (Telegram has no "history sync"; we ask politely, paced).
func (t *Connector) importDialogs(ctx context.Context) {
	st := t.sink.Store()
	if done, _ := st.SyncState(ctx, t.acct.ID, "dialogs_imported"); done == "1" {
		return
	}
	api := t.client()
	if api == nil {
		return
	}
	res, err := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{OffsetPeer: &tg.InputPeerEmpty{}, Limit: 60})
	if err != nil {
		t.floodCheck(err)
		return
	}
	var dialogs []tg.DialogClass
	var msgs []tg.MessageClass
	var users []tg.UserClass
	var chats []tg.ChatClass
	switch v := res.(type) {
	case *tg.MessagesDialogs:
		dialogs, msgs, users, chats = v.Dialogs, v.Messages, v.Users, v.Chats
	case *tg.MessagesDialogsSlice:
		dialogs, msgs, users, chats = v.Dialogs, v.Messages, v.Users, v.Chats
	default:
		return
	}
	e := entities(users, chats)
	t.remember(ctx, e)
	for _, m := range msgs {
		if mm, ok := m.(*tg.Message); ok {
			t.ingest(ctx, mm, e, false)
		}
	}
	// Recent history for the top chats, 1 request/second (Telegram's flood limits are strict).
	for i, d := range dialogs {
		dlg, ok := d.(*tg.Dialog)
		if !ok {
			continue
		}
		chatID := t.chatIDFor(ctx, dlg.Peer)
		if chatID > 0 {
			_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET unread = ? WHERE id = ?`, dlg.UnreadCount, chatID)
		}
		if i >= 15 {
			continue
		}
		peer, err := t.inputPeerFrom(ctx, dlg.Peer)
		if err != nil {
			continue
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Second):
		}
		hist, err := api.MessagesGetHistory(ctx, &tg.MessagesGetHistoryRequest{Peer: peer, Limit: 30})
		if err != nil {
			if t.floodCheck(err) {
				break
			}
			continue
		}
		if mm, ok := hist.(interface {
			GetMessages() []tg.MessageClass
			GetUsers() []tg.UserClass
			GetChats() []tg.ChatClass
		}); ok {
			he := entities(mm.GetUsers(), mm.GetChats())
			t.remember(ctx, he)
			for _, m := range mm.GetMessages() {
				if x, ok := m.(*tg.Message); ok {
					t.ingest(ctx, x, he, false)
				}
			}
		}
		if chatID > 0 {
			_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET unread = ? WHERE id = ?`, dlg.UnreadCount, chatID)
		}
	}
	_ = st.SetSyncState(ctx, t.acct.ID, "dialogs_imported", "1")
	t.sink.ChatsChanged()
}

func (t *Connector) inputPeerFrom(ctx context.Context, p tg.PeerClass) (tg.InputPeerClass, error) {
	return t.inputPeer(ctx, peerKey(p))
}

func entities(users []tg.UserClass, chats []tg.ChatClass) tg.Entities {
	e := tg.Entities{Users: map[int64]*tg.User{}, Chats: map[int64]*tg.Chat{}, Channels: map[int64]*tg.Channel{}}
	for _, u := range users {
		if x, ok := u.(*tg.User); ok {
			e.Users[x.ID] = x
		}
	}
	for _, c := range chats {
		switch x := c.(type) {
		case *tg.Chat:
			e.Chats[x.ID] = x
		case *tg.Channel:
			e.Channels[x.ID] = x
		}
	}
	return e
}

// floodCheck reports Telegram's FLOOD_WAIT (true = stop for now).
func (t *Connector) floodCheck(err error) bool {
	if d, ok := tgerr.AsFloodWait(err); ok {
		slog.Warn("telegram flood wait", "seconds", d.Seconds())
		return true
	}
	return false
}

func asRateLimited(err error) error {
	if d, ok := tgerr.AsFloodWait(err); ok {
		return &connector.RateLimitedError{RetryAfter: d, Reason: "telegram FLOOD_WAIT"}
	}
	return err
}

// ---- actions ----

func (t *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	api := t.client()
	if api == nil {
		return "", errors.New("Telegram isn't connected")
	}
	var opt message.MediaOption
	if len(out.Files) > 0 {
		f := out.Files[0]
		file, err := uploader.NewUploader(api).WithProgress(uploadProgress{out}).FromPath(ctx, f)
		if err != nil {
			return "", plainErr(err)
		}
		mt := mailfmt.MimeFor(f)
		if strings.HasPrefix(mt, "image/") && mt != "image/gif" {
			opt = message.UploadedPhoto(file, styling.Plain(out.Text))
		} else {
			opt = message.UploadedDocument(file, styling.Plain(out.Text)).Filename(filepath.Base(f)).MIME(mt)
		}
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	var upd tg.UpdatesClass
	err := t.withPeer(ctx, out.ChatRemoteID, func(peer tg.InputPeerClass) error {
		b := message.NewSender(api).To(peer)
		if id, err := strconv.Atoi(out.ReplyTo); err == nil && id > 0 {
			b.Reply(id)
		}
		var err error
		if opt != nil {
			upd, err = b.Media(ctx, opt)
		} else {
			upd, err = b.Text(ctx, out.Text)
		}
		return err
	})
	if err != nil {
		return "", plainErr(err)
	}
	return sentID(upd), nil
}

// uploadProgress passes Telegram's upload steps on to the chat bubble.
type uploadProgress struct{ out connector.Outgoing }

func (p uploadProgress) Chunk(_ context.Context, s uploader.ProgressState) error {
	p.out.Progress(s.Uploaded, s.Total)
	return nil
}

func sentID(u tg.UpdatesClass) string {
	switch v := u.(type) {
	case *tg.UpdateShortSentMessage:
		return strconv.Itoa(v.ID)
	case *tg.Updates:
		for _, x := range v.Updates {
			switch m := x.(type) {
			case *tg.UpdateMessageID:
				return strconv.Itoa(m.ID)
			case *tg.UpdateNewMessage:
				if mm, ok := m.Message.(*tg.Message); ok {
					return strconv.Itoa(mm.ID)
				}
			case *tg.UpdateNewChannelMessage:
				if mm, ok := m.Message.(*tg.Message); ok {
					return strconv.Itoa(mm.ID)
				}
			}
		}
	}
	return ""
}

func (t *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	api := t.client()
	if api == nil {
		return nil
	}
	return plainErr(t.withPeer(ctx, chatRemoteID, func(peer tg.InputPeerClass) error {
		if ch, ok := peer.(*tg.InputPeerChannel); ok {
			_, err := api.ChannelsReadHistory(ctx, &tg.ChannelsReadHistoryRequest{Channel: &tg.InputChannel{ChannelID: ch.ChannelID, AccessHash: ch.AccessHash}})
			return err
		}
		_, err := api.MessagesReadHistory(ctx, &tg.MessagesReadHistoryRequest{Peer: peer})
		return err
	}))
}

func (t *Connector) React(ctx context.Context, chatRemoteID, msgRemoteID, senderID, emoji string) error {
	api := t.client()
	if api == nil {
		return errors.New("Telegram isn't connected")
	}
	id, _ := strconv.Atoi(msgRemoteID)
	return plainErr(t.withPeer(ctx, chatRemoteID, func(peer tg.InputPeerClass) error {
		req := &tg.MessagesSendReactionRequest{Peer: peer, MsgID: id}
		if emoji != "" {
			req.Reaction = []tg.ReactionClass{&tg.ReactionEmoji{Emoticon: emoji}}
		}
		_, err := api.MessagesSendReaction(ctx, req)
		return err
	}))
}

func (t *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	api := t.client()
	if api == nil {
		return "", errors.New("not connected")
	}
	raw, err := base64.StdEncoding.DecodeString(ref)
	if err != nil {
		return "", err
	}
	var fr fileRef
	if err := json.Unmarshal(raw, &fr); err != nil {
		return "", err
	}
	var loc tg.InputFileLocationClass
	if fr.Kind == "photo" {
		loc = &tg.InputPhotoFileLocation{ID: fr.ID, AccessHash: fr.Hash, FileReference: fr.Ref, ThumbSize: fr.Thumb}
	} else {
		loc = &tg.InputDocumentFileLocation{ID: fr.ID, AccessHash: fr.Hash, FileReference: fr.Ref}
	}
	dir := filepath.Join(t.sink.DataDir(), "attachments", strconv.FormatInt(messageID, 10))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	path := filepath.Join(dir, strings.NewReplacer("/", "_", "..", "_").Replace(name))
	if _, err := downloader.NewDownloader().Download(api, loc).ToPath(ctx, path); err != nil {
		return "", asRateLimited(err)
	}
	if fr.Voice || strings.HasSuffix(strings.ToLower(path), ".ogg") || strings.HasSuffix(strings.ToLower(path), ".oga") {
		if data, err := os.ReadFile(path); err == nil {
			if wavData, err := audio.OggOpusToWAV(data); err == nil {
				return mailfmt.SaveFile(t.sink.DataDir(), messageID, strings.TrimSuffix(filepath.Base(path), filepath.Ext(path))+".wav", wavData)
			}
		}
	}
	return path, nil
}

// Edit changes one of your sent messages.
func (t *Connector) Edit(ctx context.Context, chatRemoteID, msgRemoteID, text string) error {
	api := t.client()
	if api == nil {
		return errors.New("Telegram isn't connected")
	}
	id, _ := strconv.Atoi(msgRemoteID)
	return plainErr(t.withPeer(ctx, chatRemoteID, func(peer tg.InputPeerClass) error {
		_, err := api.MessagesEditMessage(ctx, &tg.MessagesEditMessageRequest{Peer: peer, ID: id, Message: text})
		return err
	}))
}

// Unsend deletes one of your sent messages for everyone.
func (t *Connector) Unsend(ctx context.Context, chatRemoteID, msgRemoteID string) error {
	api := t.client()
	if api == nil {
		return errors.New("Telegram isn't connected")
	}
	id, _ := strconv.Atoi(msgRemoteID)
	return plainErr(t.withPeer(ctx, chatRemoteID, func(peer tg.InputPeerClass) error {
		var err error
		if ch, ok := peer.(*tg.InputPeerChannel); ok {
			_, err = api.ChannelsDeleteMessages(ctx, &tg.ChannelsDeleteMessagesRequest{Channel: &tg.InputChannel{ChannelID: ch.ChannelID, AccessHash: ch.AccessHash}, ID: []int{id}})
		} else {
			_, err = api.MessagesDeleteMessages(ctx, &tg.MessagesDeleteMessagesRequest{Revoke: true, ID: []int{id}})
		}
		return err
	}))
}
