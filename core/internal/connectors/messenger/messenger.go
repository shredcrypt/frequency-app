// Package messenger connects Facebook Messenger with Meta's own web protocol (messagix, the
// library Beeper uses). Regular chats arrive over Messenger's socket; end-to-end-encrypted chats
// over a second, encrypted connection where Frequency is registered as one of your devices.
// You sign in on facebook.com's real page; we keep only the session cookies (encrypted DB).
package messenger

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waConsumerApplication"
	"go.mau.fi/whatsmeow/proto/waMsgApplication"
	"go.mau.fi/whatsmeow/store/sqlstore"
	watypes "go.mau.fi/whatsmeow/types"
	waevents "go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-meta/pkg/messagix"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"

	"frequency/core/internal/connector"
	"frequency/core/internal/store"
)

var zlog = zerolog.New(zerolog.ConsoleWriter{Out: os.Stderr, NoColor: true}).Level(zerolog.WarnLevel).With().Timestamp().Str("lib", "messenger").Logger()

func parseCookies(header string) *cookies.Cookies {
	c := &cookies.Cookies{Platform: types.Facebook}
	vals := map[cookies.MetaCookieName]string{}
	for _, part := range strings.Split(header, ";") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if ok {
			vals[cookies.MetaCookieName(k)] = v
		}
	}
	c.UpdateValues(vals)
	return c
}

// Login verifies the cookies from the sign-in window. Returns (fbid, name, secret).
func Login(ctx context.Context, header string) (string, string, string, error) {
	c := parseCookies(header)
	if !c.IsLoggedIn() {
		return "", "", "", errors.New("Facebook sign-in didn't finish (missing session cookies)")
	}
	cl := messagix.NewClient(c, zlog, &messagix.Config{})
	user, _, err := cl.LoadMessagesPage(zlog.WithContext(ctx))
	if err != nil {
		return "", "", "", fmt.Errorf("Messenger rejected the session: %w", err)
	}
	secret, _ := json.Marshal(c)
	name := "Messenger"
	if user != nil && user.GetName() != "" {
		name = user.GetName()
	}
	return strconv.FormatInt(c.GetUserID(), 10), name, string(secret), nil
}

// DeviceStore is the whatsmeow store used for Messenger's encrypted chats (shared with WhatsApp's DB).
type DeviceStore interface {
	Container(ctx context.Context) (*sqlstore.Container, error)
}

func Factory(devices DeviceStore) func(store.Account, connector.Sink) (connector.Connector, error) {
	return func(a store.Account, s connector.Sink) (connector.Connector, error) {
		id, err := strconv.ParseInt(a.RemoteID, 10, 64)
		if err != nil {
			return nil, err
		}
		return &Connector{acct: a, sink: s, devices: devices, fbid: id, names: map[int64]string{}, threadChats: map[int64]int64{}}, nil
	}
}

type Connector struct {
	acct    store.Account
	sink    connector.Sink
	devices DeviceStore
	fbid    int64

	mu          sync.Mutex
	cl          *messagix.Client
	e2ee        *whatsmeow.Client
	namesMu     sync.RWMutex
	names       map[int64]string
	threadChats map[int64]int64
	stop        context.CancelFunc
}

func (m *Connector) Network() string { return "messenger" }

func (m *Connector) Start(ctx context.Context) error {
	raw, _ := m.sink.Store().Secret(ctx, m.acct.ID, "session")
	if raw == "" {
		m.sink.AccountState(m.acct.ID, "needs_login", "Sign in to Messenger again (Settings → Accounts)")
		return nil
	}
	c := &cookies.Cookies{}
	if err := json.Unmarshal([]byte(raw), c); err != nil {
		return err
	}
	if c.Platform == types.Unset {
		c.Platform = types.Facebook
	}
	rctx, cancel := context.WithCancel(zlog.WithContext(context.Background()))
	m.stop = cancel
	cl := messagix.NewClient(c, zlog, &messagix.Config{})
	cl.SetEventHandler(m.onEvent)
	m.mu.Lock()
	m.cl = cl
	m.mu.Unlock()
	go func() {
		_, tbl, err := cl.LoadMessagesPage(rctx)
		if err != nil {
			m.sink.AccountState(m.acct.ID, "needs_login", "Messenger needs you to sign in again: "+err.Error())
			return
		}
		m.table(rctx, tbl, false)
		if err := cl.Connect(rctx); err != nil {
			m.sink.AccountState(m.acct.ID, "error", "Messenger connection failed: "+err.Error())
		}
	}()
	return nil
}

func (m *Connector) Stop() {
	if m.stop != nil {
		m.stop()
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.cl != nil {
		m.cl.Disconnect()
	}
	if m.e2ee != nil {
		m.e2ee.Disconnect()
	}
}

func (m *Connector) onEvent(ctx context.Context, evt any) {
	switch e := evt.(type) {
	case *table.LSTable:
		m.table(ctx, e, true)
	case *messagix.ConnectedEvent:
		m.sink.AccountState(m.acct.ID, "connected", "")
		go m.connectE2EE()
	case *messagix.ReconnectedEvent:
		m.sink.AccountState(m.acct.ID, "connected", "")
	case *messagix.TransientDisconnectEvent:
		m.sink.AccountState(m.acct.ID, "connecting", "Reconnecting…")
	case *messagix.PermanentErrorEvent:
		m.sink.AccountState(m.acct.ID, "needs_login", "Messenger signed you out — sign in again in Settings")
	}
}

// ---- regular (non-encrypted) chats ----

func isGroup(t table.ThreadType) bool {
	return t == table.GROUP_THREAD || t == table.ENCRYPTED_OVER_WA_GROUP
}

func (m *Connector) getName(id int64) string {
	m.namesMu.RLock()
	n := m.names[id]
	m.namesMu.RUnlock()
	return n
}

func (m *Connector) table(ctx context.Context, t *table.LSTable, live bool) {
	st := m.sink.Store()
	if len(t.LSDeleteThenInsertContact) > 0 || len(t.LSVerifyContactRowExists) > 0 {
		m.namesMu.Lock()
		if m.names == nil {
			m.names = map[int64]string{}
		}
		for _, c := range t.LSDeleteThenInsertContact {
			m.names[c.Id] = c.Name
		}
		for _, c := range t.LSVerifyContactRowExists {
			if c.Name != "" {
				m.names[c.ContactId] = c.Name
			}
		}
		m.namesMu.Unlock()
	}
	touched := map[int64]bool{}
	for _, th := range t.LSDeleteThenInsertThread {
		kind := "dm"
		if isGroup(th.ThreadType) {
			kind = "group"
		}
		title := th.ThreadName
		if title == "" && !isGroup(th.ThreadType) {
			title = m.getName(th.ThreadKey)
		}
		if id, err := st.UpsertChat(ctx, m.acct.ID, store.ChatInfo{RemoteID: chatKey(th.ThreadKey, th.ThreadType), Kind: kind, Title: title}); err == nil {
			m.namesMu.Lock()
			m.threadChats[th.ThreadKey] = id
			m.namesMu.Unlock()
			touched[id] = true
			if th.LastReadWatermarkTimestampMs >= th.LastActivityTimestampMs {
				_ = st.MarkChatRead(ctx, id)
			}
		}
	}
	add := func(threadKey int64, msgID string, sender int64, ts int64, text string) {
		chatID := m.chatIDByThread(ctx, threadKey)
		if chatID == 0 || text == "" {
			return
		}
		fromMe := sender == m.fbid
		name := ""
		if !fromMe {
			name = m.getName(sender)
		}
		id, inserted, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, RemoteID: msgID, SenderID: strconv.FormatInt(sender, 10),
			SenderName: name, IsFromMe: fromMe, TS: ts, Body: text})
		if err == nil && inserted {
			touched[chatID] = true
			if live && !fromMe {
				m.sink.Notify(m.acct.ID, chatID, id)
			}
		}
	}
	for _, x := range t.LSUpsertMessage {
		add(x.ThreadKey, x.MessageId, x.SenderId, x.TimestampMs, x.Text)
	}
	for _, x := range t.LSInsertMessage {
		add(x.ThreadKey, x.MessageId, x.SenderId, x.TimestampMs, x.Text)
	}
	// Their read / delivered watermarks for your messages (ticks).
	for _, r := range t.LSUpdateDeliveryReceipt {
		if r.ContactId != m.fbid {
			if id := m.chatIDByThread(ctx, r.ThreadKey); id > 0 {
				if n, _ := st.UpgradeOutgoing(ctx, id, "delivered", r.DeliveredWatermarkTimestampMs); n > 0 {
					touched[id] = true
				}
			}
		}
	}
	for _, r := range t.LSUpdateReadReceipt {
		if r.ContactId != m.fbid {
			if id := m.chatIDByThread(ctx, r.ThreadKey); id > 0 {
				if n, _ := st.UpgradeOutgoing(ctx, id, "read", r.ReadWatermarkTimestampMs); n > 0 {
					touched[id] = true
				}
			}
		}
	}
	ids := make([]int64, 0, len(touched))
	for id := range touched {
		ids = append(ids, id)
	}
	if len(ids) > 0 {
		m.sink.ChatsChanged(ids...)
	}
}

// Chat ids: "t<key>" regular, "e<key>" encrypted 1:1, "g<key>" encrypted group.
func chatKey(threadKey int64, t table.ThreadType) string {
	switch t {
	case table.ENCRYPTED_OVER_WA_ONE_TO_ONE:
		return "e" + strconv.FormatInt(threadKey, 10)
	case table.ENCRYPTED_OVER_WA_GROUP:
		return "g" + strconv.FormatInt(threadKey, 10)
	}
	return "t" + strconv.FormatInt(threadKey, 10)
}

func (m *Connector) chatIDByThread(ctx context.Context, threadKey int64) int64 {
	m.namesMu.RLock()
	id := m.threadChats[threadKey]
	m.namesMu.RUnlock()
	if id != 0 {
		return id
	}
	k := strconv.FormatInt(threadKey, 10)
	_ = m.sink.Store().DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id IN (?, ?, ?)`,
		m.acct.ID, "t"+k, "e"+k, "g"+k).Scan(&id)
	if id == 0 {
		id, _ = m.sink.Store().UpsertChat(ctx, m.acct.ID, store.ChatInfo{RemoteID: "t" + k, Kind: "dm", Title: m.getName(threadKey)})
	}
	if id != 0 {
		m.namesMu.Lock()
		if m.threadChats == nil {
			m.threadChats = map[int64]int64{}
		}
		m.threadChats[threadKey] = id
		m.namesMu.Unlock()
	}
	return id
}

// ---- encrypted chats ----

func (m *Connector) connectE2EE() {
	ctx := zlog.WithContext(context.Background())
	m.mu.Lock()
	cl := m.cl
	if m.e2ee != nil || cl == nil {
		m.mu.Unlock()
		return
	}
	m.mu.Unlock()
	container, err := m.devices.Container(ctx)
	if err != nil {
		slog.Warn("messenger e2ee store", "err", err)
		return
	}
	st := m.sink.Store()
	devIDStr, _ := st.Secret(ctx, m.acct.ID, "e2ee_device")
	devID, _ := strconv.Atoi(devIDStr)
	device, _ := container.GetDevice(ctx, watypes.JID{User: m.acct.RemoteID, Device: uint16(devID), Server: watypes.MessengerServer})
	if devID == 0 || device == nil {
		device = container.NewDevice()
		cl.SetDevice(device)
		if err := cl.RegisterE2EE(ctx, m.fbid); err != nil {
			slog.Warn("messenger e2ee register", "err", err)
			return
		}
		if err := device.Save(ctx); err != nil {
			return
		}
		_ = st.SetSecret(ctx, m.acct.ID, "e2ee_device", strconv.Itoa(int(device.ID.Device)))
	} else {
		cl.SetDevice(device)
	}
	e2, err := cl.PrepareE2EEClient()
	if err != nil {
		slog.Warn("messenger e2ee prepare", "err", err)
		return
	}
	e2.AddEventHandler(m.onE2EE)
	if err := e2.Connect(); err != nil {
		slog.Warn("messenger e2ee connect", "err", err)
		return
	}
	m.mu.Lock()
	m.e2ee = e2
	m.mu.Unlock()
}

func (m *Connector) onE2EE(evt any) {
	if r, ok := evt.(*waevents.Receipt); ok {
		m.e2eeReceipt(r)
		return
	}
	e, ok := evt.(*waevents.FBMessage)
	if !ok {
		return
	}
	ca, ok := e.Message.(*waConsumerApplication.ConsumerApplication)
	if !ok {
		return
	}
	content := ca.GetPayload().GetContent()
	text := ""
	switch c := content.GetContent().(type) {
	case *waConsumerApplication.ConsumerApplication_Content_MessageText:
		text = c.MessageText.GetText()
	case *waConsumerApplication.ConsumerApplication_Content_ExtendedTextMessage:
		text = c.ExtendedTextMessage.GetText().GetText()
	default:
		text = "[attachment — open Messenger to view]"
	}
	ctx := context.Background()
	chat := e.Info.Chat
	key := "e" + chat.User
	kind := "dm"
	if chat.Server == watypes.GroupServer {
		key, kind = "g"+chat.User, "group"
	}
	st := m.sink.Store()
	title := ""
	if kind == "dm" {
		if id, err := strconv.ParseInt(chat.User, 10, 64); err == nil {
			title = m.getName(id)
		}
	}
	chatID, err := st.UpsertChat(ctx, m.acct.ID, store.ChatInfo{RemoteID: key, Kind: kind, Title: title})
	if err != nil {
		return
	}
	senderID, _ := strconv.ParseInt(e.Info.Sender.User, 10, 64)
	name := ""
	if !e.Info.IsFromMe {
		name = m.getName(senderID)
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, RemoteID: e.Info.ID, SenderID: e.Info.Sender.User,
		SenderName: name, IsFromMe: e.Info.IsFromMe, TS: e.Info.Timestamp.UnixMilli(), Body: text})
	if err == nil && inserted {
		m.sink.ChatsChanged(chatID)
		if !e.Info.IsFromMe {
			m.sink.Notify(m.acct.ID, chatID, id)
		}
	}
}

// ---- sending ----

func (m *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if len(out.Files) > 0 {
		return "", &connector.PlainError{Plain: "Frequency can't send files to Messenger yet. Send this one from messenger.com."}
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	key := out.ChatRemoteID
	if len(key) < 2 {
		return "", errors.New("bad chat")
	}
	threadKey, _ := strconv.ParseInt(key[1:], 10, 64)
	otid := methods.GenerateEpochID()
	m.mu.Lock()
	cl, e2 := m.cl, m.e2ee
	m.mu.Unlock()
	switch key[0] {
	case 'e', 'g':
		if e2 == nil {
			return "", errors.New("Messenger's encrypted connection isn't ready yet — try again in a moment")
		}
		server := watypes.MessengerServer
		if key[0] == 'g' {
			server = watypes.GroupServer
		}
		msg := &waConsumerApplication.ConsumerApplication{
			Payload: &waConsumerApplication.ConsumerApplication_Payload{
				Payload: &waConsumerApplication.ConsumerApplication_Payload_Content{
					Content: &waConsumerApplication.ConsumerApplication_Content{
						Content: &waConsumerApplication.ConsumerApplication_Content_MessageText{MessageText: &waCommon.MessageText{Text: proto.String(out.Text)}},
					},
				},
			},
		}
		id := strconv.FormatInt(otid, 10)
		_, err := e2.SendFBMessage(ctx, watypes.JID{User: key[1:], Server: server}, msg, &waMsgApplication.MessageApplication_Metadata{}, whatsmeow.SendRequestExtra{ID: id})
		if err != nil {
			return "", err
		}
		return id, nil
	default:
		if cl == nil {
			return "", errors.New("Messenger isn't connected")
		}
		_, err := cl.ExecuteTasks(zlog.WithContext(ctx), &socket.SendMessageTask{
			ThreadId: threadKey, Otid: otid, Source: table.MESSENGER_INBOX_IN_THREAD,
			InitiatingSource: table.FACEBOOK_INBOX, SendType: table.TEXT, SyncGroup: 1, Text: out.Text,
		})
		if err != nil {
			if strings.Contains(strings.ToLower(err.Error()), "rate") {
				return "", &connector.RateLimitedError{RetryAfter: 5 * time.Minute, Reason: "messenger"}
			}
			return "", err
		}
		return "", nil // the real message id arrives back over the socket
	}
}

func (m *Connector) MarkRead(ctx context.Context, chatRemoteID string) error { return nil }

// e2eeReceipt: delivered / read ticks for your messages in encrypted chats.
func (m *Connector) e2eeReceipt(r *waevents.Receipt) {
	status := ""
	switch r.Type {
	case watypes.ReceiptTypeDelivered:
		status = "delivered"
	case watypes.ReceiptTypeRead:
		status = "read"
	default:
		return
	}
	ctx := context.Background()
	st := m.sink.Store()
	var chatID int64
	_ = st.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id IN (?, ?)`,
		m.acct.ID, "e"+r.Chat.User, "g"+r.Chat.User).Scan(&chatID)
	if chatID == 0 {
		return
	}
	changed := false
	for _, id := range r.MessageIDs {
		res, err := st.DB.ExecContext(ctx, `UPDATE messages SET status = ? WHERE chat_id = ? AND remote_id = ? AND is_from_me = 1
			AND status != 'read' AND NOT (status = 'delivered' AND ? = 'delivered')`, status, chatID, id, status)
		if err == nil {
			if n, _ := res.RowsAffected(); n > 0 {
				changed = true
			}
		}
	}
	if changed {
		m.sink.ChatsChanged(chatID)
	}
}
