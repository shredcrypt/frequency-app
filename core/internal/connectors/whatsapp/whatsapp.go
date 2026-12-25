// Package whatsapp connects your WhatsApp account as a linked device (like WhatsApp Desktop)
// using whatsmeow. Your phone doesn't need to stay online. Protocol keys live in the
// encrypted state database; messages go to the normal message store.
package whatsapp

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"

	"frequency/core/internal/audio"
	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	fstore "frequency/core/internal/store"
)

func init() {
	// Present as an ordinary "Mac OS" desktop companion, like WhatsApp's own desktop clients.
	store.SetOSInfo("Mac OS", [3]uint32{14, 0, 0})
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_DESKTOP.Enum()
	store.DeviceProps.RequireFullSync = proto.Bool(false) // recent history only: faster, smaller
}

// Hub owns the shared whatsmeow device store (in the encrypted state DB).
type Hub struct {
	once      sync.Once
	container *sqlstore.Container
	err       error
	stateDB   *sql.DB
}

func NewHub(stateDB *sql.DB) *Hub { return &Hub{stateDB: stateDB} }

func (h *Hub) Container(ctx context.Context) (*sqlstore.Container, error) {
	h.once.Do(func() {
		c := sqlstore.NewWithDB(h.stateDB, "sqlite3", logger("store"))
		h.err = c.Upgrade(ctx)
		h.container = c
	})
	return h.container, h.err
}

// slog adapter at warning level (whatsmeow is chatty).
type slogger struct{ module string }

func logger(module string) waLog.Logger                 { return slogger{module} }
func (l slogger) Debugf(string, ...any)                 {}
func (l slogger) Infof(string, ...any)                  {}
func (l slogger) Warnf(msg string, args ...any)         { slog.Warn("whatsapp "+l.module+": "+fmt.Sprintf(msg, args...)) }
func (l slogger) Errorf(msg string, args ...any)        { slog.Error("whatsapp "+l.module+": "+fmt.Sprintf(msg, args...)) }
func (l slogger) Sub(module string) waLog.Logger        { return slogger{l.module + "/" + module} }

// ---- linking (QR) ----

// Link pairs a new device (engine.Linker). Returns the account's JID string and WhatsApp name.
func (h *Hub) Link(ctx context.Context, onQR func(code string)) (string, string, error) {
	jid, name, err := h.link(ctx, onQR)
	if err != nil {
		return "", "", err
	}
	if name == "" {
		name = "+" + jid.User
	}
	return jid.String(), name, nil
}

func (h *Hub) link(ctx context.Context, onQR func(code string)) (types.JID, string, error) {
	c, err := h.Container(ctx)
	if err != nil {
		return types.JID{}, "", err
	}
	dev := c.NewDevice()
	cli := whatsmeow.NewClient(dev, logger("link"))
	qrs, err := cli.GetQRChannel(ctx)
	if err != nil {
		return types.JID{}, "", err
	}
	if err := cli.Connect(); err != nil {
		return types.JID{}, "", err
	}
	defer cli.Disconnect()
	for item := range qrs {
		switch {
		case item.Event == whatsmeow.QRChannelEventCode:
			onQR(item.Code)
		case item == whatsmeow.QRChannelSuccess:
			// Wait briefly for the device JID to be saved.
			for i := 0; i < 50 && cli.Store.ID == nil; i++ {
				time.Sleep(100 * time.Millisecond)
			}
			if cli.Store.ID == nil {
				return types.JID{}, "", errors.New("paired, but WhatsApp didn't confirm the device")
			}
			// Linking again replaces the old link: drop older devices for the same number.
			if all, err := c.GetAllDevices(ctx); err == nil {
				for _, d := range all {
					if d.ID != nil && d.ID.User == cli.Store.ID.User && d.ID.Device != cli.Store.ID.Device {
						_ = c.DeleteDevice(ctx, d)
					}
				}
			}
			return cli.Store.ID.ToNonAD(), cli.Store.PushName, nil
		case item == whatsmeow.QRChannelTimeout:
			return types.JID{}, "", errors.New("the QR code expired — try again")
		case item.Event == "error":
			return types.JID{}, "", fmt.Errorf("pairing failed: %v", item.Error)
		}
	}
	return types.JID{}, "", errors.New("pairing cancelled")
}

// ---- connector ----

func Factory(hub *Hub) func(fstore.Account, connector.Sink) (connector.Connector, error) {
	return func(a fstore.Account, s connector.Sink) (connector.Connector, error) {
		return &Connector{acct: a, sink: s, hub: hub, groupNames: map[types.JID]bool{}, knownTitles: map[int64]bool{}, uploaded: map[uploadID]*waE2E.Message{}}, nil
	}
}

type Connector struct {
	acct fstore.Account
	sink connector.Sink
	hub  *Hub
	cli  *whatsmeow.Client

	mu          sync.Mutex
	ctx         context.Context
	stop        context.CancelFunc
	groupNames  map[types.JID]bool // groups whose title we already fetched
	knownTitles map[int64]bool     // DMs whose title is already non-empty
	uploaded    map[uploadID]*waE2E.Message // files that are up, by message, until the message itself is out

	avatarMu   sync.Mutex
	lastAvatar time.Time
}

var avatarClient = &http.Client{Timeout: 15 * time.Second}

// Avatar fetches a small profile picture preview. Paced to one every 2 s so it never looks like
// bulk scraping (only chats you scroll past ask for one, and each is cached forever).
func (w *Connector) Avatar(ctx context.Context, chatRemoteID, kind string) (string, error) {
	if w.cli == nil || !w.cli.IsLoggedIn() {
		return "", errors.New("not connected")
	}
	jid, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return "", nil
	}
	w.avatarMu.Lock()
	if wait := 2*time.Second - time.Since(w.lastAvatar); wait > 0 {
		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			w.avatarMu.Unlock()
			return "", ctx.Err()
		case <-timer.C:
		}
	}
	w.lastAvatar = time.Now()
	w.avatarMu.Unlock()
	info, err := w.cli.GetProfilePictureInfo(ctx, jid, &whatsmeow.GetProfilePictureParams{Preview: true})
	if err != nil || info == nil || info.URL == "" {
		return "", nil // no picture or hidden by their privacy settings
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, info.URL, nil)
	resp, err := avatarClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 512<<10))
	if len(data) == 0 {
		return "", nil
	}
	return mailfmt.SaveAvatar(w.sink.DataDir(), "wa:"+chatRemoteID+":"+info.ID, data)
}

func (w *Connector) Network() string { return "whatsapp" }

func (w *Connector) Start(ctx context.Context) error {
	c, err := w.hub.Container(ctx)
	if err != nil {
		return err
	}
	jid, err := types.ParseJID(w.acct.RemoteID)
	if err != nil {
		return err
	}
	// Accounts are keyed by phone-number JID; the stored device carries a device suffix.
	dev, err := deviceFor(ctx, c, jid)
	if err != nil {
		return err
	}
	if dev == nil {
		w.sink.AccountState(w.acct.ID, "needs_login", "Link WhatsApp again (Settings → Accounts)")
		return nil
	}
	wctx, cancel := context.WithCancel(context.Background())
	w.mu.Lock()
	w.ctx, w.stop = wctx, cancel
	w.mu.Unlock()
	w.cli = whatsmeow.NewClient(dev, logger("client"))
	media := http.DefaultTransport.(*http.Transport).Clone()
	media.ResponseHeaderTimeout = 2 * time.Minute
	w.cli.SetMediaHTTPClient(&http.Client{Transport: watchTransport{media}})
	_ = os.RemoveAll(w.uploadDir()) // left over from a Mac that was switched off mid-upload
	w.cli.AddEventHandler(w.onEvent)
	return w.cli.Connect() // auto-reconnects on its own
}

func (w *Connector) Stop() {
	w.mu.Lock()
	stop := w.stop
	w.mu.Unlock()
	if stop != nil {
		stop()
	}
	if w.cli != nil {
		w.cli.Disconnect()
	}
}

func (w *Connector) bgContext() context.Context {
	w.mu.Lock()
	ctx := w.ctx
	w.mu.Unlock()
	if ctx == nil {
		return context.Background()
	}
	return ctx
}

func (w *Connector) onEvent(evt any) {
	ctx := w.bgContext()
	switch e := evt.(type) {
	case *events.Connected:
		w.sink.AccountState(w.acct.ID, "connected", "")
		go func() { w.mergeDuplicates(ctx); w.refreshAllTitles(ctx) }()
	case *events.Contact:
		w.refreshTitle(ctx, e.JID)
	case *events.PushName:
		w.refreshTitle(ctx, e.JID)
		if !e.JIDAlt.IsEmpty() {
			w.refreshTitle(ctx, e.JIDAlt)
		}
	case *events.BusinessName:
		w.refreshTitle(ctx, e.JID)
	case *events.AppStateSyncComplete:
		// Your phone finished sending its contact list → use your saved names everywhere.
		go func() { w.mergeDuplicates(ctx); w.refreshAllTitles(ctx) }()
	case *events.Disconnected:
		w.sink.AccountState(w.acct.ID, "connecting", "Reconnecting…")
	case *events.StreamReplaced:
		w.sink.AccountState(w.acct.ID, "error", "WhatsApp was opened on another computer with this link")
	case *events.LoggedOut:
		w.sink.AccountState(w.acct.ID, "needs_login", "This device was unlinked on your phone — link again in Settings")
	case *events.TemporaryBan:
		w.sink.AccountState(w.acct.ID, "error", "WhatsApp temporarily restricted this account: "+e.String())
	case *events.Message:
		if chat := w.ingest(ctx, e, true); chat > 0 {
			w.sink.ChatsChanged(chat)
		}
	case *events.Receipt:
		w.receipt(ctx, e)
	case *events.CallOffer:
		w.callEvent(ctx, e.BasicCallMeta, "📞 Voice call", false, false)
	case *events.CallOfferNotice:
		isVideo := e.Media == "video"
		isGroup := e.Type == "group"
		label := "📞 Call"
		if isVideo {
			label = "📹 Video call"
		}
		if isGroup {
			label = "📞 Group call"
		}
		w.callEvent(ctx, e.BasicCallMeta, label, isVideo, isGroup)
	case *events.CallTerminate:
		if cs, ok := w.sink.(callSink); ok {
			cs.WhatsAppCallEnded(e.CallID)
		}
	case *events.CallAccept:
		if cs, ok := w.sink.(callSink); ok {
			cs.WhatsAppCallEnded(e.CallID)
		}
	case *events.HistorySync:
		w.history(ctx, e)
	}
}

func (w *Connector) chatTitle(ctx context.Context, jid types.JID, isGroup bool) string {
	if isGroup {
		return "" // fetched once, asynchronously (see ensureGroupName)
	}
	n, _ := w.savedName(ctx, jid)
	return n // "" keeps whatever title the chat already has
}

func (w *Connector) contactName(ctx context.Context, jid types.JID) string {
	if n, ok := w.savedName(ctx, jid); ok {
		return n
	}
	return w.numberOf(ctx, jid)
}

// savedName returns the name from your address book (synced from the phone), or the person's own
// WhatsApp name / business name if you haven't saved them. ok=false means only a number is known.
func (w *Connector) savedName(ctx context.Context, jid types.JID) (string, bool) {
	if w.cli == nil {
		return "", false
	}
	lookup := jid.ToNonAD()
	if lookup.Server == types.HiddenUserServer {
		if pn, err := w.cli.Store.LIDs.GetPNForLID(ctx, lookup); err == nil && !pn.IsEmpty() {
			lookup = pn
		}
	}
	for _, j := range []types.JID{lookup, jid.ToNonAD()} {
		if ci, err := w.cli.Store.Contacts.GetContact(ctx, j); err == nil && ci.Found {
			for _, n := range []string{ci.FullName, ci.FirstName, ci.BusinessName, ci.PushName} {
				if n != "" {
					return n, true
				}
			}
		}
	}
	return "", false
}

func (w *Connector) numberOf(ctx context.Context, jid types.JID) string {
	if w.cli == nil {
		return jid.User
	}
	lookup := jid.ToNonAD()
	if lookup.Server == types.HiddenUserServer {
		if pn, err := w.cli.Store.LIDs.GetPNForLID(ctx, lookup); err == nil && !pn.IsEmpty() {
			lookup = pn
		}
	}
	if ci, err := w.cli.Store.Contacts.GetContact(ctx, lookup); err == nil && ci.Found {
		for _, n := range []string{ci.FullName, ci.FirstName, ci.BusinessName, ci.PushName} {
			if n != "" {
				return n
			}
		}
	}
	if lookup.Server == types.DefaultUserServer {
		return "+" + lookup.User
	}
	return lookup.User
}

func (w *Connector) ensureGroupName(chatID int64, jid types.JID) {
	w.mu.Lock()
	if w.groupNames[jid] {
		w.mu.Unlock()
		return
	}
	w.groupNames[jid] = true
	w.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		info, err := w.cli.GetGroupInfo(ctx, jid)
		if err != nil || info.Name == "" {
			return
		}
		_, _ = w.sink.Store().UpsertChat(ctx, w.acct.ID, fstore.ChatInfo{RemoteID: jid.String(), Kind: "group", Title: info.Name})
		w.sink.ChatsChanged(chatID)
	}()
}

// ingest stores one message. live=false for history sync (no notifications).
func (w *Connector) ingest(ctx context.Context, e *events.Message, live bool) int64 {
	st := w.sink.Store()
	info := e.Info
	if info.Chat.Server == types.BroadcastServer && info.Chat.User == "status" {
		return 0 // skip Status updates
	}
	kind := "dm"
	if info.IsGroup {
		kind = "group"
	}
	alt := info.SenderAlt
	if info.IsFromMe {
		alt = info.RecipientAlt
	}
	chatJID := w.canonical(ctx, info.Chat, alt)
	title := w.chatTitle(ctx, chatJID, info.IsGroup)
	chatID, err := st.UpsertChat(ctx, w.acct.ID, fstore.ChatInfo{RemoteID: chatJID.String(), Kind: kind, Title: title})
	if err != nil {
		return 0
	}
	if !info.IsGroup {
		w.mu.Lock()
		hasTitle := title != "" || w.knownTitles[chatID]
		if hasTitle {
			w.knownTitles[chatID] = true
		}
		w.mu.Unlock()
		if !hasTitle {
			// Brand-new chat with no saved name yet: show the number until the name arrives.
			_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET title = ? WHERE id = ? AND title = ''`, w.numberOf(ctx, chatJID), chatID)
			w.mu.Lock()
			w.knownTitles[chatID] = true
			w.mu.Unlock()
		}
	}
	if info.IsGroup {
		w.ensureGroupName(chatID, chatJID)
	}
	m := e.Message
	if m == nil {
		return 0
	}

	// Reactions, edits, deletions modify existing messages.
	if r := m.GetReactionMessage(); r != nil {
		sender := info.Sender.ToNonAD().String()
		_, _ = st.ApplyReaction(ctx, chatID, r.GetKey().GetID(), fstore.Reaction{Key: r.GetText(), Sender: sender, FromMe: info.IsFromMe}, r.GetText() == "")
		return chatID
	}
	if p := m.GetProtocolMessage(); p != nil {
		switch p.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET deleted = 1, body = '' WHERE chat_id = ? AND remote_id = ?`, chatID, p.GetKey().GetID())
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			if body, _ := textOf(p.GetEditedMessage()); body != "" {
				_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET body = ?, edited_ts = ? WHERE chat_id = ? AND remote_id = ?`,
					body, info.Timestamp.UnixMilli(), chatID, p.GetKey().GetID())
			}
		}
		return chatID
	}

	body, msgKind := textOf(m)
	if v := m.GetVideoMessage(); v != nil && v.GetGifPlayback() {
		msgKind = "gif" // WhatsApp GIFs are short silent MP4s
	}
	media := mediaOf(m)
	if body == "" && media == nil {
		return 0 // calls, polls, system stubs…: not shown yet
	}
	senderName := ""
	if !info.IsFromMe {
		senderName = info.PushName
		if senderName == "" || info.IsGroup {
			if n := w.contactName(ctx, info.Sender); n != "" && !strings.HasPrefix(n, "+") {
				senderName = n
			}
		}
		if senderName == "" {
			senderName = w.contactName(ctx, info.Sender)
		}
	}
	replyTo := ""
	if ci := contextInfo(m); ci != nil {
		replyTo = ci.GetStanzaID()
	}
	msgID, inserted, err := st.InsertMessage(ctx, fstore.Message{
		ChatID: chatID, RemoteID: info.ID, SenderID: info.Sender.ToNonAD().String(), SenderName: senderName,
		IsFromMe: info.IsFromMe, TS: info.Timestamp.UnixMilli(), Kind: msgKind, Body: body, ReplyTo: replyTo,
	})
	if err != nil || !inserted {
		return chatID
	}
	if media != nil {
		w.saveMedia(ctx, msgID, m, media)
	}
	if live && !info.IsFromMe {
		w.sink.Notify(w.acct.ID, chatID, msgID)
	}
	return chatID
}

type mediaInfo struct {
	kind, mime, name string
	size             int64
	thumb            []byte
}

func mediaOf(m *waE2E.Message) *mediaInfo {
	switch {
	case m.GetImageMessage() != nil:
		x := m.GetImageMessage()
		return &mediaInfo{"image", x.GetMimetype(), "photo" + ext(x.GetMimetype()), int64(x.GetFileLength()), x.GetJPEGThumbnail()}
	case m.GetVideoMessage() != nil:
		x := m.GetVideoMessage()
		return &mediaInfo{"video", x.GetMimetype(), "video" + ext(x.GetMimetype()), int64(x.GetFileLength()), x.GetJPEGThumbnail()}
	case m.GetAudioMessage() != nil:
		x := m.GetAudioMessage()
		return &mediaInfo{"audio", x.GetMimetype(), "voice" + ext(x.GetMimetype()), int64(x.GetFileLength()), nil}
	case m.GetDocumentMessage() != nil:
		x := m.GetDocumentMessage()
		return &mediaInfo{"file", x.GetMimetype(), x.GetFileName(), int64(x.GetFileLength()), x.GetJPEGThumbnail()}
	case m.GetStickerMessage() != nil:
		x := m.GetStickerMessage()
		return &mediaInfo{"sticker", x.GetMimetype(), "sticker.webp", int64(x.GetFileLength()), nil}
	}
	return nil
}

func ext(mt string) string { return mailfmt.ExtFor(mt) }

// saveMedia stores the tiny inline thumbnail now; the full file downloads only when you open it.
func (w *Connector) saveMedia(ctx context.Context, msgID int64, m *waE2E.Message, mi *mediaInfo) {
	ref, _ := proto.Marshal(m)
	var thumbPath any
	if len(mi.thumb) > 0 {
		if p, err := mailfmt.SaveFile(w.sink.DataDir(), msgID, "thumb.jpg", mi.thumb); err == nil {
			thumbPath = p
		}
	}
	_, _ = w.sink.Store().DB.ExecContext(ctx,
		`INSERT INTO attachments (message_id, mime, name, size, remote_ref, thumb_path) VALUES (?, ?, ?, ?, ?, ?)`,
		msgID, mi.mime, mi.name, mi.size, base64.StdEncoding.EncodeToString(ref), thumbPath)
}

// FetchAttachment downloads and decrypts the full media on demand.
func (w *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(ref)
	if err != nil {
		return "", err
	}
	var m waE2E.Message
	if err := proto.Unmarshal(raw, &m); err != nil {
		return "", err
	}
	data, err := w.cli.DownloadAny(ctx, &m)
	if err != nil {
		return "", err
	}
	// Voice notes are Ogg Opus, which macOS can't play: convert once to a small WAV.
	if a := m.GetAudioMessage(); a != nil && (strings.Contains(a.GetMimetype(), "ogg") || strings.Contains(a.GetMimetype(), "opus")) {
		if wavData, err := audio.OggOpusToWAV(data); err == nil {
			return mailfmt.SaveFile(w.sink.DataDir(), messageID, strings.TrimSuffix(name, filepath.Ext(name))+".wav", wavData)
		}
	}
	return mailfmt.SaveFile(w.sink.DataDir(), messageID, name, data)
}

func contextInfo(m *waE2E.Message) *waE2E.ContextInfo {
	switch {
	case m.GetExtendedTextMessage() != nil:
		return m.GetExtendedTextMessage().GetContextInfo()
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetContextInfo()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetContextInfo()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetContextInfo()
	case m.GetAudioMessage() != nil:
		return m.GetAudioMessage().GetContextInfo()
	}
	return nil
}

func textOf(m *waE2E.Message) (string, string) {
	if m == nil {
		return "", "text"
	}
	switch {
	case m.GetConversation() != "":
		return m.GetConversation(), "text"
	case m.GetExtendedTextMessage() != nil:
		return m.GetExtendedTextMessage().GetText(), "text"
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetCaption(), "image"
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetCaption(), "video"
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetCaption(), "file"
	case m.GetAudioMessage() != nil:
		return "", "audio"
	case m.GetStickerMessage() != nil:
		return "", "sticker"
	case m.GetLocationMessage() != nil:
		l := m.GetLocationMessage()
		return fmt.Sprintf("📍 %s https://maps.apple.com/?ll=%f,%f", l.GetName(), l.GetDegreesLatitude(), l.GetDegreesLongitude()), "text"
	case m.GetContactMessage() != nil:
		return "👤 " + m.GetContactMessage().GetDisplayName(), "text"
	case m.GetContactsArrayMessage() != nil:
		var names []string
		for _, c := range m.GetContactsArrayMessage().GetContacts() {
			names = append(names, c.GetDisplayName())
		}
		return "👤 " + strings.Join(names, ", "), "text"
	case m.GetLiveLocationMessage() != nil:
		l := m.GetLiveLocationMessage()
		return fmt.Sprintf("📍 Live location https://maps.apple.com/?ll=%f,%f", l.GetDegreesLatitude(), l.GetDegreesLongitude()), "text"
	case m.GetGroupInviteMessage() != nil:
		return "👥 Group invite: " + m.GetGroupInviteMessage().GetGroupName(), "text"
	}
	for _, p := range []*waE2E.PollCreationMessage{m.GetPollCreationMessage(), m.GetPollCreationMessageV2(), m.GetPollCreationMessageV3()} {
		if p != nil {
			var b strings.Builder
			b.WriteString("📊 Poll: " + p.GetName())
			for _, o := range p.GetOptions() {
				b.WriteString("\n○ " + o.GetOptionName())
			}
			b.WriteString("\n(vote on your phone)")
			return b.String(), "text"
		}
	}
	return "", "text"
}

func (w *Connector) receipt(ctx context.Context, e *events.Receipt) {
	status := ""
	switch e.Type {
	case types.ReceiptTypeDelivered:
		status = "delivered"
	case types.ReceiptTypeRead, types.ReceiptTypeReadSelf:
		status = "read"
	default:
		return
	}
	if !e.IsFromMe && e.Type != types.ReceiptTypeReadSelf {
		// someone else's receipt for our message
	}
	st := w.sink.Store()
	chat := w.canonical(ctx, e.Chat, types.EmptyJID).String()
	var chatID int64
	if err := st.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ?`, w.acct.ID, chat).Scan(&chatID); err != nil {
		return
	}
	if e.Type == types.ReceiptTypeReadSelf {
		// You read this chat on your phone → clear unread here too.
		_ = st.MarkChatRead(ctx, chatID)
		w.sink.ChatsChanged(chatID)
		return
	}
	for _, id := range e.MessageIDs {
		_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET status = ? WHERE chat_id = ? AND remote_id = ? AND is_from_me = 1 AND status != 'read'`, status, chatID, id)
	}
	w.sink.ChatsChanged(chatID)
}

// history imports the recent conversations WhatsApp sends right after linking.
func (w *Connector) history(ctx context.Context, e *events.HistorySync) {
	cutoff := time.Now().AddDate(0, 0, -30)
	touched := map[int64]bool{}
	for _, conv := range e.Data.GetConversations() {
		if ctx.Err() != nil {
			return
		}
		chatJID, err := types.ParseJID(conv.GetID())
		if err != nil {
			continue
		}
		convChats := map[int64]bool{}
		msgs := conv.GetMessages()
		if len(msgs) > 200 {
			msgs = msgs[:200] // newest first in history sync
		}
		for _, hm := range msgs {
			evt, err := w.cli.ParseWebMessage(chatJID, hm.GetMessage())
			if err != nil || evt.Info.Timestamp.Before(cutoff) {
				continue
			}
			if id := w.ingest(ctx, evt, false); id > 0 {
				touched[id] = true
				convChats[id] = true
			}
		}
		if name := conv.GetName(); name != "" {
			if id, err := w.sink.Store().UpsertChat(ctx, w.acct.ID, fstore.ChatInfo{RemoteID: w.canonical(ctx, chatJID, types.EmptyJID).String(), Kind: kindOf(chatJID), Title: name}); err == nil {
				touched[id] = true
				convChats[id] = true
			}
		}
		// History arrives with chats you've already read: don't flood unread counts.
		if conv.GetUnreadCount() == 0 {
			for id := range convChats {
				_ = w.sink.Store().MarkChatRead(ctx, id)
			}
		}
	}
	ids := make([]int64, 0, len(touched))
	for id := range touched {
		ids = append(ids, id)
	}
	if len(ids) > 0 {
		w.sink.ChatsChanged(ids...)
	}
}

func kindOf(j types.JID) string {
	if j.Server == types.GroupServer {
		return "group"
	}
	return "dm"
}

// ---- sending ----

func (w *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if w.cli == nil || !w.cli.IsLoggedIn() {
		return "", errors.New("WhatsApp isn't connected")
	}
	to, err := types.ParseJID(out.ChatRemoteID)
	if err != nil {
		return "", err
	}
	var msg *waE2E.Message
	if len(out.Files) > 0 {
		w.mu.Lock()
		msg = w.uploaded[uploadID{out.MessageID, out.TS}] // an earlier try uploaded it and only the message itself is missing
		w.mu.Unlock()
		if msg == nil {
			if msg, err = w.mediaMessage(ctx, out); err != nil {
				return "", err
			}
			w.mu.Lock()
			w.uploaded[uploadID{out.MessageID, out.TS}] = msg
			w.mu.Unlock()
		}
	} else {
		ext := &waE2E.ExtendedTextMessage{Text: proto.String(out.Text)}
		if out.ReplyTo != "" {
			ext.ContextInfo = w.quote(ctx, out.ChatRemoteID, out.ReplyTo)
		}
		if ext.ContextInfo == nil {
			msg = &waE2E.Message{Conversation: proto.String(out.Text)}
		} else {
			msg = &waE2E.Message{ExtendedTextMessage: ext}
		}
	}
	if err := out.GoingOut(); err != nil {
		w.forgetUpload(uploadID{out.MessageID, out.TS})
		return "", err
	}
	// Past this point the message must not be cut off halfway by the upload's clock.
	sctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 60*time.Second)
	defer cancel()
	resp, err := w.cli.SendMessage(sctx, to, msg, whatsmeow.SendRequestExtra{ID: w.messageID(out)})
	if err != nil {
		if e := strings.ToLower(err.Error()); strings.Contains(e, "rate-overlimit") || strings.Contains(e, "rate limit") || strings.Contains(e, "429") {
			return "", &connector.RateLimitedError{RetryAfter: time.Minute, Reason: "whatsapp"}
		}
		return "", err
	}
	if len(out.Files) > 0 {
		w.keepRef(sctx, out, msg)
		w.forgetUpload(uploadID{out.MessageID, out.TS})
	}
	return resp.ID, nil
}

func (w *Connector) forgetUpload(id uploadID) {
	w.mu.Lock()
	delete(w.uploaded, id)
	w.mu.Unlock()
}

func (w *Connector) quote(ctx context.Context, chat, replyTo string) *waE2E.ContextInfo {
	var sender, body string
	var fromMe bool
	err := w.sink.Store().DB.QueryRowContext(ctx, `
		SELECT m.sender_id, m.body, m.is_from_me FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND c.remote_id = ? AND m.remote_id = ?`, w.acct.ID, chat, replyTo).Scan(&sender, &body, &fromMe)
	if err != nil {
		return nil
	}
	if fromMe {
		sender = w.cli.Store.ID.ToNonAD().String()
	}
	return &waE2E.ContextInfo{
		StanzaID:      proto.String(replyTo),
		Participant:   proto.String(sender),
		QuotedMessage: &waE2E.Message{Conversation: proto.String(body)},
	}
}

// MarkRead sends read receipts for the newest incoming messages in the chat.
func (w *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	if w.cli == nil || !w.cli.IsLoggedIn() {
		return nil
	}
	chat, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	rows, err := w.sink.Store().DB.QueryContext(ctx, `
		SELECT m.remote_id, m.sender_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND c.remote_id = ? AND m.is_from_me = 0 AND m.remote_id IS NOT NULL
		ORDER BY m.ts DESC LIMIT 20`, w.acct.ID, chatRemoteID)
	if err != nil {
		return err
	}
	bySender := map[string][]types.MessageID{}
	for rows.Next() {
		var id, sender string
		rows.Scan(&id, &sender)
		bySender[sender] = append(bySender[sender], id)
	}
	rows.Close()
	for sender, ids := range bySender {
		s, _ := types.ParseJID(sender)
		_ = w.cli.MarkRead(ctx, ids, time.Now(), chat, s)
	}
	return nil
}

// React sends (or with "" removes) a reaction.
func (w *Connector) React(ctx context.Context, chatRemoteID, msgRemoteID, senderID, emoji string) error {
	chat, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	sender, _ := types.ParseJID(senderID)
	_, err = w.cli.SendMessage(ctx, chat, w.cli.BuildReaction(chat, sender, msgRemoteID, emoji))
	return err
}

// deviceFor finds the stored device for an account's phone-number JID (newest link wins).
func deviceFor(ctx context.Context, c *sqlstore.Container, jid types.JID) (*store.Device, error) {
	all, err := c.GetAllDevices(ctx)
	if err != nil {
		return nil, err
	}
	return pickDevice(all, jid), nil
}

func pickDevice(all []*store.Device, jid types.JID) *store.Device {
	var best *store.Device
	for _, d := range all {
		if d.ID == nil || d.ID.User != jid.User || d.ID.Server != jid.Server {
			continue
		}
		if best == nil || d.ID.Device > best.ID.Device {
			best = d
		}
	}
	return best
}

// refreshTitle re-applies the best known name to one person's chat.
func (w *Connector) refreshTitle(ctx context.Context, jid types.JID) {
	name, ok := w.savedName(ctx, jid)
	if !ok {
		return
	}
	ids := []string{jid.ToNonAD().String()}
	if w.cli != nil {
		if jid.Server == types.DefaultUserServer {
			if lid, err := w.cli.Store.LIDs.GetLIDForPN(ctx, jid.ToNonAD()); err == nil && !lid.IsEmpty() {
				ids = append(ids, lid.String())
			}
		} else if jid.Server == types.HiddenUserServer {
			if pn, err := w.cli.Store.LIDs.GetPNForLID(ctx, jid.ToNonAD()); err == nil && !pn.IsEmpty() {
				ids = append(ids, pn.String())
			}
		}
	}
	st := w.sink.Store()
	for _, id := range ids {
		var chatID int64
		if err := st.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ? AND kind = 'dm' AND title != ?`, w.acct.ID, id, name).Scan(&chatID); err == nil {
			_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET title = ? WHERE id = ?`, name, chatID)
			w.sink.ChatsChanged(chatID)
		}
	}
}

// refreshAllTitles renames every one-to-one chat that still shows a bare number.
func (w *Connector) refreshAllTitles(ctx context.Context) {
	rows, err := w.sink.Store().DB.QueryContext(ctx, `SELECT remote_id FROM chats WHERE account_id = ? AND kind = 'dm'`, w.acct.ID)
	if err != nil {
		return
	}
	var jids []types.JID
	for rows.Next() {
		var r string
		rows.Scan(&r)
		if j, err := types.ParseJID(r); err == nil {
			jids = append(jids, j)
		}
	}
	rows.Close()
	for _, j := range jids {
		if ctx.Err() != nil {
			return
		}
		w.refreshTitle(ctx, j)
	}
}

// canonical picks one id per person: WhatsApp addresses people either by phone number or by a
// private "LID"; both mean the same chat, so we always file it under the phone number when known.
func (w *Connector) canonical(ctx context.Context, jid, alt types.JID) types.JID {
	jid = jid.ToNonAD()
	if jid.Server != types.HiddenUserServer {
		return jid
	}
	if !alt.IsEmpty() && alt.Server == types.DefaultUserServer {
		return alt.ToNonAD()
	}
	if w.cli != nil {
		if pn, err := w.cli.Store.LIDs.GetPNForLID(ctx, jid); err == nil && !pn.IsEmpty() {
			return pn.ToNonAD()
		}
	}
	return jid
}

// mergeDuplicates folds chats stored under a person's LID into their phone-number chat.
func (w *Connector) mergeDuplicates(ctx context.Context) {
	st := w.sink.Store()
	rows, err := st.DB.QueryContext(ctx, `SELECT id, remote_id FROM chats WHERE account_id = ? AND kind = 'dm' AND remote_id LIKE '%@lid'`, w.acct.ID)
	if err != nil {
		return
	}
	type lidChat struct {
		id  int64
		jid types.JID
	}
	var lids []lidChat
	for rows.Next() {
		var id int64
		var r string
		rows.Scan(&id, &r)
		if j, err := types.ParseJID(r); err == nil {
			lids = append(lids, lidChat{id, j})
		}
	}
	rows.Close()
	for _, l := range lids {
		if ctx.Err() != nil {
			return
		}
		pn := w.canonical(ctx, l.jid, types.EmptyJID)
		if pn.Server == types.HiddenUserServer {
			continue // phone number not known yet
		}
		var into int64
		if err := st.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ?`, w.acct.ID, pn.String()).Scan(&into); err != nil {
			_ = st.RekeyChat(ctx, l.id, pn.String()) // only the LID chat exists: just re-file it
			w.sink.ChatsChanged(l.id)
			continue
		}
		if err := st.MergeChats(ctx, l.id, into); err == nil {
			slog.Info("whatsapp merged duplicate chat", "into", into)
			w.sink.ChatsChanged(into)
		}
	}
}

// ResetConnection reconnects right away (called when the Mac's network changes).
func (w *Connector) ResetConnection() {
	if w.cli != nil {
		w.cli.ResetConnection()
	}
}

// Edit changes one of your sent messages (WhatsApp allows this for 15 minutes).
func (w *Connector) Edit(ctx context.Context, chatRemoteID, msgRemoteID, text string) error {
	chat, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	_, err = w.cli.SendMessage(ctx, chat, w.cli.BuildEdit(chat, msgRemoteID, &waE2E.Message{Conversation: proto.String(text)}))
	return err
}

// Unsend deletes one of your sent messages for everyone.
func (w *Connector) Unsend(ctx context.Context, chatRemoteID, msgRemoteID string) error {
	chat, err := types.ParseJID(chatRemoteID)
	if err != nil {
		return err
	}
	_, err = w.cli.SendMessage(ctx, chat, w.cli.BuildRevoke(chat, types.EmptyJID, msgRemoteID))
	return err
}


type callSink interface {
	WhatsAppCall(accountID, chatID int64, callID, fromJID, callerName, phone string, isVideo, isGroup bool)
	WhatsAppCallEnded(callID string)
}

// RejectCall declines a ringing incoming WhatsApp call on the network.
func (w *Connector) RejectCall(ctx context.Context, callFrom, callID string) error {
	if w.cli == nil || !w.cli.IsLoggedIn() {
		return errors.New("WhatsApp isn't connected")
	}
	from, err := types.ParseJID(callFrom)
	if err != nil {
		return err
	}
	return w.cli.RejectCall(ctx, from, callID)
}

// callEvent emits a live incoming-call event for Frequency's call banner and records the call in chat.
func (w *Connector) callEvent(ctx context.Context, meta types.BasicCallMeta, text string, isVideo, isGroup bool) {
	st := w.sink.Store()
	from := meta.From
	if meta.CallCreator.User != "" {
		from = meta.CallCreator
	}
	from = w.canonical(ctx, from, meta.CallCreatorAlt)
	chatJID := from
	if !meta.GroupJID.IsEmpty() {
		chatJID = meta.GroupJID
	}
	var chatID int64
	_ = st.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ?`, w.acct.ID, chatJID.String()).Scan(&chatID)
	callerName := w.contactName(ctx, from)
	phone := ""
	if from.Server == types.DefaultUserServer {
		phone = from.User
	}
	if cs, ok := w.sink.(callSink); ok {
		cs.WhatsAppCall(w.acct.ID, chatID, meta.CallID, from.String(), callerName, phone, isVideo, isGroup)
	}
	if chatID == 0 {
		return // no chat with them yet: nothing to attach the call record to
	}
	id, inserted, err := st.InsertMessage(ctx, fstore.Message{ChatID: chatID, RemoteID: "call:" + meta.CallID, SenderID: from.String(),
		TS: meta.Timestamp.UnixMilli(), Kind: "text", Body: text})
	if err != nil || !inserted {
		return
	}
	w.sink.ChatsChanged(chatID)
	w.sink.Notify(w.acct.ID, chatID, id)
}