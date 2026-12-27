// Package signal links your Signal account as a secondary device (like Signal Desktop) using
// signalmeow + Signal's own Rust crypto library. Messages stay end-to-end encrypted until they
// reach this Mac; keys live in the encrypted state database.
package signal

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog"
	"go.mau.fi/util/dbutil"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-signal/pkg/libsignalgo"
	"go.mau.fi/mautrix-signal/pkg/signalmeow"
	"go.mau.fi/mautrix-signal/pkg/signalmeow/events"
	"go.mau.fi/mautrix-signal/pkg/signalmeow/protobuf/signalpb"
	sstore "go.mau.fi/mautrix-signal/pkg/signalmeow/store"
	"go.mau.fi/mautrix-signal/pkg/signalmeow/types"

	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

// zerolog → stderr at warn level (the library is chatty).
var zlog = zerolog.New(zerolog.ConsoleWriter{Out: os.Stderr, NoColor: true}).Level(zerolog.WarnLevel).With().Timestamp().Str("lib", "signal").Logger()

type Hub struct {
	once      sync.Once
	container *sstore.Container
	err       error
	stateDB   *sql.DB
}

func NewHub(stateDB *sql.DB) *Hub { return &Hub{stateDB: stateDB} }

func (h *Hub) Container(ctx context.Context) (*sstore.Container, error) {
	h.once.Do(func() {
		db, err := dbutil.NewWithDB(h.stateDB, "sqlite3")
		if err != nil {
			h.err = err
			return
		}
		c := sstore.NewStore(db, dbutil.ZeroLogger(zlog))
		h.err = c.Upgrade(ctx)
		h.container = c
	})
	return h.container, h.err
}

func deviceName() string {
	n, _ := os.Hostname()
	n = strings.TrimSuffix(n, ".local")
	if n == "" {
		return "Mac"
	}
	return n
}

// Link implements engine.Linker: shows a QR (sgnl:// link) to scan from the Signal phone app.
func (h *Hub) Link(ctx context.Context, onQR func(code string)) (string, string, error) {
	c, err := h.Container(ctx)
	if err != nil {
		return "", "", err
	}
	ctx = zlog.WithContext(ctx)
	for resp := range signalmeow.PerformProvisioning(ctx, c, deviceName(), false) {
		if resp.Err != nil {
			return "", "", fmt.Errorf("Signal linking failed: %w", resp.Err)
		}
		switch resp.State {
		case signalmeow.StateProvisioningURLReceived:
			onQR(resp.ProvisioningURL)
		case signalmeow.StateProvisioningDataReceived:
			d := resp.ProvisioningData
			if d == nil || d.ACI == uuid.Nil {
				return "", "", errors.New("Signal didn't return an account id")
			}
			name := d.Number
			if name == "" {
				name = "Signal"
			}
			return d.ACI.String(), name, nil
		}
	}
	if ctx.Err() != nil {
		return "", "", ctx.Err()
	}
	return "", "", errors.New("Signal linking ended unexpectedly (the code may have expired)")
}

func Factory(hub *Hub) func(store.Account, connector.Sink) (connector.Connector, error) {
	return func(a store.Account, s connector.Sink) (connector.Connector, error) {
		return &Connector{acct: a, sink: s, hub: hub, groups: map[string]bool{}, contactNames: map[uuid.UUID]string{}}, nil
	}
}

type Connector struct {
	acct         store.Account
	sink         connector.Sink
	hub          *Hub
	cli          *signalmeow.Client
	stop         context.CancelFunc
	mu           sync.Mutex
	groups       map[string]bool
	contactNames map[uuid.UUID]string
	// Files on their way out, by message. Kept after a failure so the next try carries on.
	uploads map[uploadID][]*signalmeow.PendingAttachment
}

// uploadID is one message's files. The time is part of it, so a message can never pick up another's files.
type uploadID struct{ message, ts int64 }

// maxFile is the most Signal's own apps send or open. Its server takes more, but then the other
// person can't download it (seen 17 Dec 2026 with a 140 MB file).
const maxFile = 100 << 20

func (s *Connector) Network() string { return "signal" }

func (s *Connector) Start(ctx context.Context) error {
	c, err := s.hub.Container(ctx)
	if err != nil {
		return err
	}
	aci, err := uuid.Parse(s.acct.RemoteID)
	if err != nil {
		return err
	}
	dev, err := c.DeviceByACI(ctx, aci)
	if err != nil {
		return err
	}
	if dev == nil {
		s.sink.AccountState(s.acct.ID, "needs_login", "Link Signal again (Settings → Accounts)")
		return nil
	}
	s.cli = signalmeow.NewClient(dev, zlog, s.onEvent)
	_ = os.RemoveAll(s.uploadDir()) // left over from a Mac that was switched off mid-upload
	s.ensureNoteToSelf(ctx)
	ctx, cancel := context.WithCancel(zlog.WithContext(context.Background()))
	s.stop = cancel
	go s.connectLoop(ctx)
	return nil
}

func (s *Connector) connectLoop(ctx context.Context) {
	backoff := 2 * time.Second
	first := true
	for ctx.Err() == nil {
		statuses, err := s.cli.StartReceiveLoops(ctx)
		if err != nil {
			s.sink.AccountState(s.acct.ID, "error", "Can't reach Signal; retrying")
			select {
			case <-ctx.Done():
				return
			case <-time.After(backoff):
			}
			backoff = min(backoff*2, 2*time.Minute)
			continue
		}
		backoff = 2 * time.Second
		if first {
			first = false
			go func() {
				_ = s.cli.RegisterCapabilities(ctx)
				_ = s.cli.SendContactSyncRequest(ctx) // names for your contacts
			}()
		}
		connectedAt := time.Time{}
		for st := range statuses {
			switch st.Event {
			case signalmeow.SignalConnectionEventConnected:
				connectedAt = time.Now()
				s.sink.AccountState(s.acct.ID, "connected", "")
			case signalmeow.SignalConnectionEventDisconnected:
				s.sink.AccountState(s.acct.ID, "connecting", "Reconnecting…")
			case signalmeow.SignalConnectionEventLoggedOut:
				s.sink.AccountState(s.acct.ID, "needs_login", "This device was unlinked in Signal — link again in Settings")
				_ = s.cli.StopReceiveLoops()
				return
			case signalmeow.SignalConnectionEventFatalError:
				s.sink.AccountState(s.acct.ID, "error", "Signal connection error: "+errString(st.Err))
			}
		}
		_ = s.cli.StopReceiveLoops()
		if ctx.Err() != nil {
			return
		}
		// If the stream dropped immediately without a healthy session, back off instead of tight-looping.
		if connectedAt.IsZero() || time.Since(connectedAt) < 10*time.Second {
			timer := time.NewTimer(backoff)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			backoff = min(backoff*2, 2*time.Minute)
		}
	}
}

func errString(err error) string {
	if err == nil {
		return "unknown"
	}
	return err.Error()
}

func (s *Connector) Stop() {
	if s.stop != nil {
		s.stop()
	}
	if s.cli != nil {
		_ = s.cli.StopReceiveLoops()
	}
}

// noteToSelf is what Signal's own apps call the chat with yourself.
const noteToSelf = "Note to Self"

// ensureNoteToSelf puts Note to Self in the chat list even when nothing was written there since this
// Mac was linked (Signal doesn't send old chats to a newly linked computer).
func (s *Connector) ensureNoteToSelf(ctx context.Context) {
	st := s.sink.Store()
	id, err := st.UpsertChat(ctx, s.acct.ID, store.ChatInfo{RemoteID: s.cli.Store.ACI.String(), Kind: "dm", Title: noteToSelf})
	if err != nil {
		slog.Warn("signal: couldn't add Note to Self", "err", err)
		return
	}
	// has_contacted: writing to yourself never counts as contacting a new person.
	_, _ = st.DB.ExecContext(ctx, `UPDATE chats SET has_contacted = 1, last_ts = CASE WHEN last_ts = 0 THEN ? ELSE last_ts END WHERE id = ?`, store.Now(), id)
	s.sink.ChatsChanged(id)
}

// OnlyMe reports whether a chat has nobody in it but the account's owner.
func (s *Connector) OnlyMe(_ context.Context, chatRemoteID string) (bool, error) {
	if s.cli == nil {
		return false, errors.New("Signal isn't connected")
	}
	sid, err := libsignalgo.ServiceIDFromString(chatRemoteID)
	return err == nil && sid == s.cli.Store.ACIServiceID(), nil
}

// Signal identifies a message by author + sent timestamp.
func msgID(author uuid.UUID, ts uint64) string { return author.String() + "|" + strconv.FormatUint(ts, 10) }

func (s *Connector) onEvent(evt events.SignalEvent) bool {
	ctx := context.Background()
	switch e := evt.(type) {
	case *events.ChatEvent:
		s.chatEvent(ctx, e)
	case *events.Call:
		if e.IsRinging && !s.isFromMe(e.Info.Sender) {
			s.callEvent(context.Background(), e)
		}
	case *events.Receipt:
		s.receipt(ctx, e)
	case *events.ReadSelf:
		s.readSelf(ctx, e)
	case *events.ContactList:
		s.contacts(ctx, e)
	case *events.LoggedOut:
		s.sink.AccountState(s.acct.ID, "needs_login", "Signal logged this device out — link again in Settings")
	}
	return true
}

func (s *Connector) isFromMe(aci uuid.UUID) bool { return s.cli != nil && aci == s.cli.Store.ACI }

func (s *Connector) chatFor(ctx context.Context, chatID string) (int64, bool, error) {
	isGroup := !strings.Contains(chatID, "-") || len(chatID) > 40 // group ids are base64, users are UUIDs
	if _, err := libsignalgo.ServiceIDFromString(chatID); err == nil {
		isGroup = false
	}
	kind := "dm"
	if isGroup {
		kind = "group"
	}
	title := ""
	if !isGroup {
		if sid, err := libsignalgo.ServiceIDFromString(chatID); err == nil {
			title = s.name(ctx, sid.UUID)
		}
	}
	id, err := s.sink.Store().UpsertChat(ctx, s.acct.ID, store.ChatInfo{RemoteID: chatID, Kind: kind, Title: title})
	if err == nil && isGroup {
		s.ensureGroupName(id, chatID)
	}
	return id, isGroup, err
}

func (s *Connector) name(ctx context.Context, aci uuid.UUID) string {
	if s.cli == nil {
		return ""
	}
	if s.isFromMe(aci) {
		return noteToSelf
	}
	s.mu.Lock()
	if cached, ok := s.contactNames[aci]; ok {
		s.mu.Unlock()
		return cached
	}
	s.mu.Unlock()
	r, err := s.cli.ContactByACI(ctx, aci)
	if err != nil || r == nil {
		return ""
	}
	resolved := r.E164
	for _, n := range []string{r.Nickname, r.ContactName, r.Profile.Name} {
		if n != "" {
			resolved = n
			break
		}
	}
	if resolved != "" {
		s.mu.Lock()
		if s.contactNames == nil {
			s.contactNames = map[uuid.UUID]string{}
		}
		s.contactNames[aci] = resolved
		s.mu.Unlock()
	}
	return resolved
}

func (s *Connector) ensureGroupName(chatID int64, gid string) {
	s.mu.Lock()
	if s.groups[gid] {
		s.mu.Unlock()
		return
	}
	s.groups[gid] = true
	s.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(zlog.WithContext(context.Background()), 30*time.Second)
		defer cancel()
		g, _, err := s.cli.RetrieveGroupByID(ctx, types.GroupIdentifier(gid), 0)
		if err != nil || g == nil || g.Title == "" {
			return
		}
		_, _ = s.sink.Store().UpsertChat(ctx, s.acct.ID, store.ChatInfo{RemoteID: gid, Kind: "group", Title: g.Title})
		s.sink.ChatsChanged(chatID)
	}()
}

func (s *Connector) chatEvent(ctx context.Context, e *events.ChatEvent) {
	st := s.sink.Store()
	chatID, _, err := s.chatFor(ctx, e.Info.ChatID)
	if err != nil {
		return
	}
	fromMe := s.isFromMe(e.Info.Sender)
	switch c := e.Event.(type) {
	case *signalpb.DataMessage:
		if r := c.GetReaction(); r != nil {
			target := uuid.MustParse(orNil(r.GetTargetAuthorAci()))
			_, _ = st.ApplyReaction(ctx, chatID, msgID(target, r.GetTargetSentTimestamp()),
				store.Reaction{Key: r.GetEmoji(), Sender: e.Info.Sender.String(), FromMe: fromMe}, r.GetRemove())
			s.sink.ChatsChanged(chatID)
			return
		}
		if d := c.GetDelete(); d != nil {
			_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET deleted = 1, body = '' WHERE chat_id = ? AND remote_id = ?`,
				chatID, msgID(e.Info.Sender, d.GetTargetSentTimestamp()))
			s.sink.ChatsChanged(chatID)
			return
		}
		s.insertData(ctx, chatID, e.Info.Sender, fromMe, c, true)
	case *signalpb.TypingMessage:
		if !fromMe {
			if t, ok := s.sink.(interface{ Typing(int64, string, bool) }); ok {
				t.Typing(chatID, s.name(ctx, e.Info.Sender), c.GetAction() == signalpb.TypingMessage_STARTED)
			}
		}
	case *signalpb.EditMessage:
		if dm := c.GetDataMessage(); dm != nil && dm.GetBody() != "" {
			_, _ = st.DB.ExecContext(ctx, `UPDATE messages SET body = ?, edited_ts = ? WHERE chat_id = ? AND remote_id = ?`,
				dm.GetBody(), int64(dm.GetTimestamp()), chatID, msgID(e.Info.Sender, c.GetTargetSentTimestamp()))
			s.sink.ChatsChanged(chatID)
		}
	}
}

func orNil(s string) string {
	if s == "" {
		return uuid.Nil.String()
	}
	return s
}

func (s *Connector) insertData(ctx context.Context, chatID int64, sender uuid.UUID, fromMe bool, dm *signalpb.DataMessage, live bool) {
	st := s.sink.Store()
	body := dm.GetBody()
	kind := "text"
	atts := dm.GetAttachments()
	if len(atts) > 0 { // with or without a caption: "text" hides the picture in the chat
		kind = kindOf(atts[0].GetContentType())
	}
	if len(atts) > 0 && (atts[0].GetFlags()&uint32(signalpb.AttachmentPointer_GIF) != 0 || atts[0].GetContentType() == "image/gif") {
		kind = "gif"
	}
	if body == "" && len(atts) == 0 {
		if dm.GetSticker() != nil {
			kind = "sticker"
		} else {
			return // group updates, expiry timers, profile key updates…
		}
	}
	replyTo := ""
	if q := dm.GetQuote(); q != nil {
		replyTo = msgID(uuid.MustParse(orNil(q.GetAuthorAci())), q.GetId())
	}
	senderName := ""
	if !fromMe {
		senderName = s.name(ctx, sender)
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{
		ChatID: chatID, RemoteID: msgID(sender, dm.GetTimestamp()), SenderID: sender.String(), SenderName: senderName,
		IsFromMe: fromMe, TS: int64(dm.GetTimestamp()), Kind: kind, Body: body, ReplyTo: replyTo,
	})
	if err != nil || !inserted {
		return
	}
	for _, a := range atts {
		ref, _ := proto.Marshal(a)
		name := a.GetFileName()
		if name == "" {
			name = kindOf(a.GetContentType()) + ext(a.GetContentType())
		}
		var thumb any
		if len(a.GetThumbnail()) > 0 {
			if p, err := mailfmt.SaveFile(s.sink.DataDir(), id, "thumb.jpg", a.GetThumbnail()); err == nil {
				thumb = p
			}
		}
		_, _ = st.DB.ExecContext(ctx, `INSERT INTO attachments (message_id, mime, name, size, width, height, remote_ref, thumb_path) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
			id, a.GetContentType(), name, a.GetSize(), a.GetWidth(), a.GetHeight(), base64.StdEncoding.EncodeToString(ref), thumb)
	}
	s.sink.ChatsChanged(chatID)
	if live && !fromMe {
		s.sink.Notify(s.acct.ID, chatID, id)
	}
}

func kindOf(ct string) string {
	switch {
	case strings.HasPrefix(ct, "image/"):
		return "image"
	case strings.HasPrefix(ct, "video/"):
		return "video"
	case strings.HasPrefix(ct, "audio/"):
		return "audio"
	}
	return "file"
}

func ext(mt string) string { return mailfmt.ExtFor(mt) }

func (s *Connector) receipt(ctx context.Context, e *events.Receipt) {
	status := ""
	switch e.Content.GetType() {
	case signalpb.ReceiptMessage_DELIVERY:
		status = "delivered"
	case signalpb.ReceiptMessage_READ, signalpb.ReceiptMessage_VIEWED:
		status = "read"
	default:
		return
	}
	tss := e.Content.GetTimestamp()
	if len(tss) == 0 {
		return
	}
	me := s.cli.Store.ACI
	db := s.sink.Store().DB
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return
	}
	defer tx.Rollback()
	stmt, err := tx.PrepareContext(ctx, `
		UPDATE messages SET status = ? WHERE remote_id = ? AND is_from_me = 1 AND status != 'read'
		AND chat_id IN (SELECT id FROM chats WHERE account_id = ?) RETURNING chat_id`)
	if err != nil {
		return
	}
	defer stmt.Close()
	seen := map[int64]struct{}{}
	var changed []int64
	for _, ts := range tss {
		rows, err := stmt.QueryContext(ctx, status, msgID(me, ts), s.acct.ID)
		if err != nil {
			continue
		}
		for rows.Next() {
			var cid int64
			if rows.Scan(&cid) == nil {
				if _, ok := seen[cid]; !ok {
					seen[cid] = struct{}{}
					changed = append(changed, cid)
				}
			}
		}
		_ = rows.Err()
		rows.Close()
	}
	if err := tx.Commit(); err == nil && len(changed) > 0 {
		s.sink.ChatsChanged(changed...)
	}
}

// readSelf: you read messages on your phone → clear unread here.
func (s *Connector) readSelf(ctx context.Context, e *events.ReadSelf) {
	if len(e.Messages) == 0 {
		return
	}
	db := s.sink.Store().DB
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return
	}
	defer tx.Rollback()
	findStmt, err := tx.PrepareContext(ctx, `
		SELECT m.chat_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND m.remote_id = ?`)
	if err != nil {
		return
	}
	defer findStmt.Close()
	markStmt, err := tx.PrepareContext(ctx, `UPDATE chats SET unread = 0, marked_unread = 0 WHERE id = ? AND (unread != 0 OR marked_unread != 0)`)
	if err != nil {
		return
	}
	defer markStmt.Close()
	seen := map[int64]struct{}{}
	var changed []int64
	for _, r := range e.Messages {
		var chatID int64
		if err := findStmt.QueryRowContext(ctx, s.acct.ID, msgID(uuid.MustParse(orNil(r.GetSenderAci())), r.GetTimestamp())).Scan(&chatID); err == nil {
			if _, ok := seen[chatID]; !ok {
				seen[chatID] = struct{}{}
				if res, err := markStmt.ExecContext(ctx, chatID); err == nil {
					if n, _ := res.RowsAffected(); n > 0 {
						changed = append(changed, chatID)
					}
				}
			}
		}
	}
	if err := tx.Commit(); err == nil && len(changed) > 0 {
		s.sink.ChatsChanged(changed...)
	}
}

func (s *Connector) contacts(ctx context.Context, e *events.ContactList) {
	if len(e.Contacts) == 0 {
		return
	}
	type contactUpdate struct {
		aci  uuid.UUID
		name string
	}
	updates := make([]contactUpdate, 0, len(e.Contacts))
	var cleared []uuid.UUID
	for _, r := range e.Contacts {
		if r.ACI == uuid.Nil || s.isFromMe(r.ACI) {
			continue
		}
		name := r.Nickname
		if name == "" {
			name = r.ContactName
		}
		if name == "" {
			name = r.Profile.Name
		}
		if name == "" {
			cleared = append(cleared, r.ACI)
			continue
		}
		updates = append(updates, contactUpdate{aci: r.ACI, name: name})
	}
	if len(updates) == 0 {
		if len(cleared) > 0 {
			s.mu.Lock()
			for _, aci := range cleared {
				delete(s.contactNames, aci)
			}
			s.mu.Unlock()
		}
		return
	}
	st := s.sink.Store()
	tx, err := st.DB.BeginTx(ctx, nil)
	if err != nil {
		return
	}
	defer tx.Rollback()
	var updated int64
	for _, u := range updates {
		if res, err := tx.ExecContext(ctx, `UPDATE chats SET title = ? WHERE account_id = ? AND remote_id = ? AND title != ?`, u.name, s.acct.ID, u.aci.String(), u.name); err == nil {
			if n, _ := res.RowsAffected(); n > 0 {
				updated += n
			}
		}
	}
	if err := tx.Commit(); err == nil {
		s.mu.Lock()
		if s.contactNames == nil {
			s.contactNames = map[uuid.UUID]string{}
		}
		for _, aci := range cleared {
			delete(s.contactNames, aci)
		}
		for _, u := range updates {
			s.contactNames[u.aci] = u.name
		}
		s.mu.Unlock()
		if updated > 0 {
			s.sink.ChatsChanged()
		}
	}
}

// ---- sending ----

func (s *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if s.cli == nil || !s.cli.IsLoggedIn() {
		return "", errors.New("Signal isn't connected")
	}
	ctx = zlog.WithContext(ctx)
	// The same time on every try: Signal drops a second message with the same sender and time, so
	// a try that went through without us hearing back can't turn into a duplicate.
	ts := uint64(out.TS)
	if ts == 0 {
		ts = uint64(time.Now().UnixMilli())
	}
	dm := &signalpb.DataMessage{Timestamp: proto.Uint64(ts)}
	if out.Text != "" {
		dm.Body = proto.String(out.Text)
	}
	if out.ReplyTo != "" {
		if author, sent, ok := splitID(out.ReplyTo); ok {
			dm.Quote = &signalpb.DataMessage_Quote{Id: proto.Uint64(sent), AuthorAci: proto.String(author)}
		}
	}
	atts, err := s.upload(ctx, out)
	if err != nil {
		return "", err
	}
	dm.Attachments = atts
	if err := out.GoingOut(); err != nil {
		s.dropUploads(uploadID{out.MessageID, out.TS})
		return "", err
	}
	// Past this point the message must not be cut off halfway by the upload's clock.
	sctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 60*time.Second)
	defer cancel()
	if err := s.send(sctx, out.ChatRemoteID, &signalpb.Content{Content: &signalpb.Content_DataMessage{DataMessage: dm}}); err != nil {
		return "", err // the uploads are kept, so the next try only sends the message
	}
	for i, ptr := range atts { // so the file can be fetched again if the local copy is ever lost
		if ref, err := proto.Marshal(ptr); err == nil && i < len(out.Files) {
			_, _ = s.sink.Store().DB.ExecContext(sctx, `UPDATE attachments SET remote_ref = ? WHERE message_id = ? AND local_path = ?`,
				base64.StdEncoding.EncodeToString(ref), out.MessageID, out.Files[i])
		}
	}
	s.dropUploads(uploadID{out.MessageID, out.TS})
	return msgID(s.cli.Store.ACI, ts), nil
}

// upload sends every file of a message to Signal's storage, continuing where an earlier try stopped.
func (s *Connector) upload(ctx context.Context, out connector.Outgoing) ([]*signalpb.AttachmentPointer, error) {
	if len(out.Files) == 0 {
		return nil, nil
	}
	for _, f := range out.Files {
		if st, err := os.Stat(f); err == nil && st.Size() > maxFile {
			return nil, tooBig(f, signalmeow.ErrAttachmentTooLarge)
		}
	}
	key := uploadID{out.MessageID, out.TS}
	s.sweepUploads(ctx, key)
	s.mu.Lock()
	if s.uploads == nil {
		s.uploads = map[uploadID][]*signalmeow.PendingAttachment{}
	}
	pend := s.uploads[key]
	s.mu.Unlock()
	if len(pend) != len(out.Files) {
		dir := s.uploadDir()
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, err
		}
		for _, f := range out.Files[len(pend):] {
			p, err := s.cli.PrepareAttachment(ctx, f, dir)
			if errors.Is(err, signalmeow.ErrAttachmentTooLarge) {
				return nil, tooBig(f, err)
			} else if errors.Is(err, syscall.ENOSPC) {
				return nil, &connector.PlainError{Plain: "Your Mac's disk is full, so " + filepath.Base(f) + " couldn't be prepared.", Err: err}
			} else if err != nil {
				return nil, err
			}
			pend = append(pend, p)
			s.mu.Lock()
			s.uploads[key] = pend
			s.mu.Unlock()
		}
	}
	var total, before int64
	for _, p := range pend {
		total += p.Size()
	}
	atts := make([]*signalpb.AttachmentPointer, 0, len(pend))
	for i, p := range pend {
		ptr, err := p.Upload(ctx, func(sent, _ int64) { out.Progress(before+sent, total) })
		if err != nil {
			if errors.Is(context.Cause(ctx), connector.ErrStopped) {
				s.dropUploads(uploadID{out.MessageID, out.TS})
			}
			if errors.Is(err, signalmeow.ErrAttachmentTooLarge) {
				s.dropUploads(uploadID{out.MessageID, out.TS})
				return nil, tooBig(out.Files[i], err)
			}
			if refused := (*signalmeow.UploadStatusError)(nil); errors.As(err, &refused) && refused.Status == http.StatusTooManyRequests {
				return nil, &connector.RateLimitedError{RetryAfter: 2 * time.Minute, Reason: "signal"}
			}
			return nil, err
		}
		before += p.Size()
		m := out.FileMedia(i)
		ptr.ContentType = proto.String(m.Mime)
		ptr.FileName = proto.String(filepath.Base(out.Files[i]))
		if m.Width > 0 && m.Height > 0 {
			ptr.Width, ptr.Height = proto.Uint32(uint32(m.Width)), proto.Uint32(uint32(m.Height))
		}
		if mailfmt.IsGIF(out.Files[i]) {
			ptr.Flags = proto.Uint32(uint32(signalpb.AttachmentPointer_GIF))
		}
		atts = append(atts, ptr)
	}
	return atts, nil
}

func tooBig(path string, err error) error {
	plain := filepath.Base(path) + " is too big for Signal (it takes up to 100 MB per file)."
	if strings.HasPrefix(mailfmt.MimeFor(path), "video/") {
		plain += " Attach it again and press Shrink to make it smaller."
	}
	return &connector.PlainError{Plain: plain, Err: err}
}

// uploadDir holds the encrypted copies of files on their way out. Emptied at every start.
func (s *Connector) uploadDir() string {
	return filepath.Join(s.sink.DataDir(), "uploads", "signal-"+strconv.FormatInt(s.acct.ID, 10))
}

// sweepUploads lets go of files whose message was removed or has given up.
func (s *Connector) sweepUploads(ctx context.Context, keep uploadID) {
	s.mu.Lock()
	ids := make([]uploadID, 0, len(s.uploads))
	for id := range s.uploads {
		if id != keep {
			ids = append(ids, id)
		}
	}
	s.mu.Unlock()
	for _, id := range ids {
		if m, err := s.sink.Store().Message(ctx, id.message); err != nil || m.TS != id.ts || (m.Status != "sending" && m.Status != "queued") {
			s.dropUploads(id)
		}
	}
}

func (s *Connector) dropUploads(id uploadID) {
	s.mu.Lock()
	pend := s.uploads[id]
	delete(s.uploads, id)
	s.mu.Unlock()
	for _, p := range pend {
		p.Close()
	}
}

func (s *Connector) send(ctx context.Context, chat string, content *signalpb.Content) error {
	if sid, err := libsignalgo.ServiceIDFromString(chat); err == nil {
		res := s.cli.SendMessage(ctx, sid, content)
		if !res.WasSuccessful {
			return classify(res.Error)
		}
		return nil
	}
	res, err := s.cli.SendGroupMessage(ctx, types.GroupIdentifier(chat), content)
	if err != nil {
		return classify(err)
	}
	if len(res.SuccessfullySentTo) == 0 && len(res.FailedToSendTo) > 0 {
		return classify(res.FailedToSendTo[0].Error)
	}
	return nil
}

// classify maps Signal's 413/428 (rate limit / captcha challenge) to the engine's 2× backoff.
func classify(err error) error {
	if err == nil {
		return errors.New("Signal didn't accept the message")
	}
	msg := err.Error()
	if strings.Contains(msg, "413") || strings.Contains(msg, "428") || strings.Contains(strings.ToLower(msg), "rate") {
		return &connector.RateLimitedError{RetryAfter: 2 * time.Minute, Reason: "signal"}
	}
	return err
}

func splitID(id string) (string, uint64, bool) {
	a, b, ok := strings.Cut(id, "|")
	if !ok {
		return "", 0, false
	}
	ts, err := strconv.ParseUint(b, 10, 64)
	return a, ts, err == nil
}

func (s *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	if s.cli == nil || !s.cli.IsLoggedIn() {
		return nil
	}
	rows, err := s.sink.Store().DB.QueryContext(ctx, `
		SELECT m.remote_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND c.remote_id = ? AND m.is_from_me = 0 AND m.remote_id IS NOT NULL
		ORDER BY m.ts DESC LIMIT 20`, s.acct.ID, chatRemoteID)
	if err != nil {
		return err
	}
	bySender := map[string][]uint64{}
	for rows.Next() {
		var id string
		rows.Scan(&id)
		if a, ts, ok := splitID(id); ok {
			bySender[a] = append(bySender[a], ts)
		}
	}
	rows.Close()
	for a, tss := range bySender {
		aci, err := uuid.Parse(a)
		if err != nil {
			continue
		}
		content := &signalpb.Content{Content: &signalpb.Content_ReceiptMessage{ReceiptMessage: &signalpb.ReceiptMessage{Type: signalpb.ReceiptMessage_READ.Enum(), Timestamp: tss}}}
		_ = s.cli.SendMessage(zlog.WithContext(ctx), libsignalgo.NewACIServiceID(aci), content)
	}
	return nil
}

func (s *Connector) React(ctx context.Context, chatRemoteID, msgRemoteID, senderID, emoji string) error {
	author, ts, ok := splitID(msgRemoteID)
	if !ok {
		return errors.New("can't react to this message")
	}
	r := &signalpb.DataMessage_Reaction{Emoji: proto.String(emoji), TargetAuthorAci: proto.String(author), TargetSentTimestamp: proto.Uint64(ts)}
	if emoji == "" {
		r.Remove = proto.Bool(true)
		r.Emoji = proto.String("👍")
	}
	return s.send(zlog.WithContext(ctx), chatRemoteID, &signalpb.Content{Content: &signalpb.Content_DataMessage{DataMessage: &signalpb.DataMessage{
		Timestamp: proto.Uint64(uint64(time.Now().UnixMilli())), Reaction: r,
	}}})
}

// FetchAttachment downloads and decrypts the full attachment from Signal's CDN on demand.
func (s *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(ref)
	if err != nil {
		return "", err
	}
	var ptr signalpb.AttachmentPointer
	if err := proto.Unmarshal(raw, &ptr); err != nil {
		return "", err
	}
	data, err := signalmeow.DownloadAttachmentWithPointer(zlog.WithContext(ctx), &ptr, nil, nil)
	if err != nil {
		return "", err
	}
	return mailfmt.SaveFile(s.sink.DataDir(), messageID, name, data)
}

var _ = slog.Info

// Avatar downloads a contact's Signal profile photo (decrypted with their profile key). DMs only.
func (s *Connector) Avatar(ctx context.Context, chatRemoteID, kind string) (string, error) {
	if s.cli == nil || kind != "dm" {
		return "", nil
	}
	sid, err := libsignalgo.ServiceIDFromString(chatRemoteID)
	if err != nil {
		return "", nil
	}
	ctx = zlog.WithContext(ctx)
	prof, err := s.cli.RetrieveProfileByID(ctx, sid.UUID, 24*time.Hour)
	if err != nil || prof == nil || prof.AvatarPath == "" {
		return "", nil
	}
	data, err := s.cli.DownloadUserAvatar(ctx, prof.AvatarPath, prof.Key)
	if err != nil || len(data) == 0 {
		return "", nil
	}
	return mailfmt.SaveAvatar(s.sink.DataDir(), "signal:"+chatRemoteID+":"+prof.AvatarPath, data)
}

// Edit changes one of your sent messages (Signal allows this for 24 hours).
func (s *Connector) Edit(ctx context.Context, chatRemoteID, msgRemoteID, text string) error {
	_, ts, ok := splitID(msgRemoteID)
	if !ok {
		return errors.New("can't edit this message")
	}
	return s.send(zlog.WithContext(ctx), chatRemoteID, &signalpb.Content{Content: &signalpb.Content_EditMessage{EditMessage: &signalpb.EditMessage{
		TargetSentTimestamp: proto.Uint64(ts),
		DataMessage:         &signalpb.DataMessage{Body: proto.String(text), Timestamp: proto.Uint64(uint64(time.Now().UnixMilli()))},
	}}})
}

// Unsend deletes one of your sent messages for everyone.
func (s *Connector) Unsend(ctx context.Context, chatRemoteID, msgRemoteID string) error {
	_, ts, ok := splitID(msgRemoteID)
	if !ok {
		return errors.New("can't delete this message")
	}
	return s.send(zlog.WithContext(ctx), chatRemoteID, &signalpb.Content{Content: &signalpb.Content_DataMessage{DataMessage: &signalpb.DataMessage{
		Timestamp: proto.Uint64(uint64(time.Now().UnixMilli())),
		Delete:    &signalpb.DataMessage_Delete{TargetSentTimestamp: proto.Uint64(ts)},
	}}})
}


// callEvent shows an incoming Signal call in the chat and notifies (calls are answered on the phone).
func (s *Connector) callEvent(ctx context.Context, e *events.Call) {
	st := s.sink.Store()
	chatID, _, err := s.chatFor(ctx, e.Info.ChatID)
	if err != nil {
		return
	}
	ts := int64(e.Timestamp)
	if ts == 0 {
		ts = time.Now().UnixMilli()
	}
	id, inserted, err := st.InsertMessage(ctx, store.Message{ChatID: chatID, RemoteID: "call:" + strconv.FormatInt(ts, 10),
		SenderID: e.Info.Sender.String(), SenderName: s.name(ctx, e.Info.Sender), TS: ts, Kind: "text", Body: "📞 Signal call — answer on your phone"})
	if err != nil || !inserted {
		return
	}
	s.sink.ChatsChanged(chatID)
	s.sink.Notify(s.acct.ID, chatID, id)
}