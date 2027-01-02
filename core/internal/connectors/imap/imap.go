// Package imap is the generic mail connector for any provider (your company domain on
// Microsoft 365, Zoho, Fastmail, …): IMAP IDLE for push delivery, SMTP for sending.
package imap

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"strconv"
	"slices"
	"strings"
	"sync"
	"time"

	goimap "github.com/emersion/go-imap"
	"github.com/emersion/go-imap/client"
	"github.com/emersion/go-sasl"
	"github.com/emersion/go-smtp"

	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

// Config is stored (without the password) in accounts.config.
type Config struct {
	Email    string `json:"email"`
	Name     string `json:"name"`
	Username string `json:"username"`
	IMAPHost string `json:"imap_host"`
	IMAPPort int    `json:"imap_port"` // 993 = TLS, 143 = STARTTLS
	SMTPHost string `json:"smtp_host"`
	SMTPPort int    `json:"smtp_port"` // 465 = TLS, 587 = STARTTLS
}

func Factory(a store.Account, s connector.Sink) (connector.Connector, error) {
	var cfg Config
	if err := json.Unmarshal([]byte(a.Config), &cfg); err != nil {
		return nil, fmt.Errorf("mail settings: %w", err)
	}
	return &Connector{acct: a, sink: s, cfg: cfg}, nil
}

type Connector struct {
	acct store.Account
	sink connector.Sink
	cfg  Config
	stop context.CancelFunc
	mu   sync.Mutex
}

func (m *Connector) Network() string { return "imap" }

func (m *Connector) Start(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	m.stop = cancel
	go m.loop(ctx)
	return nil
}

func (m *Connector) Stop() {
	if m.stop != nil {
		m.stop()
	}
}

func (m *Connector) password(ctx context.Context) string {
	p, _ := m.sink.Store().Secret(ctx, m.acct.ID, "password")
	return p
}

func (m *Connector) dial(ctx context.Context) (*client.Client, error) {
	addr := fmt.Sprintf("%s:%d", m.cfg.IMAPHost, m.cfg.IMAPPort)
	var c *client.Client
	var err error
	dialer := &net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}
	tc := &tls.Config{ServerName: m.cfg.IMAPHost, MinVersion: tls.VersionTLS12}
	if m.cfg.IMAPPort == 143 {
		if c, err = client.DialWithDialer(dialer, addr); err == nil {
			err = c.StartTLS(tc)
		}
	} else {
		c, err = client.DialWithDialerTLS(dialer, addr, tc)
	}
	if err != nil {
		return nil, err
	}
	c.Timeout = 60 * time.Second
	user := m.cfg.Username
	if user == "" {
		user = m.cfg.Email
	}
	if err := c.Login(user, m.password(ctx)); err != nil {
		c.Logout()
		return nil, &authError{err}
	}
	return c, nil
}

type authError struct{ error }

func (m *Connector) loop(ctx context.Context) {
	backoff := 2 * time.Second
	for ctx.Err() == nil {
		err := m.session(ctx)
		if ctx.Err() != nil {
			return
		}
		var ae *authError
		if errors.As(err, &ae) {
			m.sink.AccountState(m.acct.ID, "needs_login", "The mail server rejected the password: "+ae.Error())
			select {
			case <-ctx.Done():
				return
			case <-time.After(5 * time.Minute):
			}
			continue
		}
		slog.Warn("imap session", "account", m.acct.ID, "err", err)
		m.sink.AccountState(m.acct.ID, "error", "Reconnecting to "+m.cfg.IMAPHost)
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, 2*time.Minute)
	}
}

// session: connect, catch up, then IDLE (server pushes new mail instantly) until something changes.
func (m *Connector) session(ctx context.Context) error {
	c, err := m.dial(ctx)
	if err != nil {
		return err
	}
	defer c.Logout()
	st := m.sink.Store()
	mbox, err := c.Select("INBOX", true)
	if err != nil {
		return err
	}
	validity := strconv.FormatUint(uint64(mbox.UidValidity), 10)
	if v, _ := st.SyncState(ctx, m.acct.ID, "uidvalidity"); v != validity {
		_ = st.SetSyncState(ctx, m.acct.ID, "uidvalidity", validity)
		_ = st.SetSyncState(ctx, m.acct.ID, "last_uid", "0")
	}
	m.sink.AccountState(m.acct.ID, "connected", "")
	for ctx.Err() == nil {
		if err := m.catchUp(ctx, c); err != nil {
			return err
		}
		updates := make(chan client.Update, 16)
		c.Updates = updates
		stop := make(chan struct{})
		done := make(chan error, 1)
		go func() { done <- c.Idle(stop, &client.IdleOptions{LogoutTimeout: 25 * time.Minute, PollInterval: time.Minute}) }()
		select {
		case <-ctx.Done():
			close(stop)
			<-done
			return nil
		case <-updates:
			close(stop)
		case <-time.After(25 * time.Minute):
			close(stop)
		case err := <-done:
			c.Updates = nil
			if err != nil {
				return err
			}
			continue
		}
		err := <-done
		c.Updates = nil
		if err != nil {
			return err
		}
	}
	return nil
}

func (m *Connector) catchUp(ctx context.Context, c *client.Client) error {
	st := m.sink.Store()
	lastStr, _ := st.SyncState(ctx, m.acct.ID, "last_uid")
	last, _ := strconv.ParseUint(lastStr, 10, 32)
	var uids []uint32
	if last == 0 {
		crit := goimap.NewSearchCriteria()
		crit.Since = time.Now().AddDate(0, 0, -30)
		found, err := c.UidSearch(crit)
		if err != nil {
			return err
		}
		uids = found
	} else {
		seq := new(goimap.SeqSet)
		seq.AddRange(uint32(last)+1, 0)
		crit := goimap.NewSearchCriteria()
		crit.Uid = seq
		found, err := c.UidSearch(crit)
		if err != nil {
			return err
		}
		for _, u := range found {
			if u > uint32(last) {
				uids = append(uids, u)
			}
		}
	}
	live := last != 0
	touched := map[int64]bool{}
	for i := 0; i < len(uids); i += 50 {
		batch := uids[i:min(i+50, len(uids))]
		seq := new(goimap.SeqSet)
		seq.AddNum(batch...)
		section := &goimap.BodySectionName{Peek: true}
		items := []goimap.FetchItem{goimap.FetchUid, goimap.FetchFlags, goimap.FetchRFC822Size, goimap.FetchInternalDate, section.FetchItem()}
		ch := make(chan *goimap.Message, 50)
		errc := make(chan error, 1)
		go func() { errc <- c.UidFetch(seq, items, ch) }()
		for msg := range ch {
			raw := msg.GetBody(section)
			if raw == nil {
				continue
			}
			var buf bytes.Buffer
			buf.ReadFrom(raw)
			if chat := m.ingest(ctx, msg.Uid, msg.Flags, msg.InternalDate, buf.Bytes(), live); chat > 0 {
				touched[chat] = true
			}
			if uint64(msg.Uid) > last {
				last = uint64(msg.Uid)
			}
		}
		if err := <-errc; err != nil {
			return err
		}
		_ = st.SetSyncState(ctx, m.acct.ID, "last_uid", strconv.FormatUint(last, 10))
	}
	if err := m.syncFlags(ctx, c, touched); err != nil {
		slog.Warn("imap flags", "err", err)
	}
	ids := make([]int64, 0, len(touched))
	for id := range touched {
		_ = st.RecomputeMailThread(ctx, id)
		ids = append(ids, id)
	}
	if len(ids) > 0 {
		m.sink.ChatsChanged(ids...)
	}
	return nil
}

// syncFlags refreshes read/unread for recent messages (changes made on your phone show up here).
func (m *Connector) syncFlags(ctx context.Context, c *client.Client, touched map[int64]bool) error {
	st := m.sink.Store()
	rows, err := st.DB.QueryContext(ctx, `
		SELECT m.id, m.chat_id, m.remote_id FROM messages m JOIN chats ch ON ch.id = m.chat_id
		WHERE ch.account_id = ? AND m.remote_id LIKE 'uid:%' ORDER BY m.ts DESC LIMIT 300`, m.acct.ID)
	if err != nil {
		return err
	}
	type row struct{ id, chat int64 }
	byUID := map[uint32]row{}
	seq := new(goimap.SeqSet)
	for rows.Next() {
		var r row
		var remote string
		rows.Scan(&r.id, &r.chat, &remote)
		if u, err := strconv.ParseUint(strings.TrimPrefix(remote, "uid:"), 10, 32); err == nil {
			byUID[uint32(u)] = r
			seq.AddNum(uint32(u))
		}
	}
	rows.Close()
	if len(byUID) == 0 {
		return nil
	}
	ch := make(chan *goimap.Message, 64)
	errc := make(chan error, 1)
	go func() { errc <- c.UidFetch(seq, []goimap.FetchItem{goimap.FetchUid, goimap.FetchFlags}, ch) }()
	seen := map[uint32]bool{}
	for msg := range ch {
		r, ok := byUID[msg.Uid]
		if !ok {
			continue
		}
		seen[msg.Uid] = true
		labels := labelsFor(msg.Flags)
		if cur, err := st.MailLabels(ctx, r.id); err == nil && !sameLabels(cur, labels) {
			_ = st.SetMailLabels(ctx, r.id, labels)
			touched[r.chat] = true
		}
	}
	if err := <-errc; err != nil {
		return err
	}
	// Gone from INBOX (archived/moved elsewhere) → archive locally.
	for u, r := range byUID {
		if !seen[u] {
			if cur, err := st.MailLabels(ctx, r.id); err == nil && len(cur) > 0 {
				_ = st.SetMailLabels(ctx, r.id, nil)
				touched[r.chat] = true
			}
		}
	}
	return nil
}

func labelsFor(flags []string) []string {
	labels := []string{"INBOX"}
	seen := false
	for _, f := range flags {
		if f == goimap.SeenFlag {
			seen = true
		}
	}
	if !seen {
		labels = append(labels, "UNREAD")
	}
	return labels
}

func sameLabels(a, b []string) bool {
	return strings.Join(a, ",") == strings.Join(b, ",")
}

// threadKey groups replies with the message that started the conversation.
func threadKey(p mailfmt.Parsed) string {
	if refs := strings.Fields(p.Header.Refs); len(refs) > 0 {
		return "t:" + strings.Trim(refs[0], "<>")
	}
	if p.Header.RFCID != "" {
		return "t:" + strings.Trim(p.Header.RFCID, "<>")
	}
	return "s:" + strings.ToLower(mailfmt.CleanSubject(p.Header.Subject))
}

func (m *Connector) ingest(ctx context.Context, uid uint32, flags []string, date time.Time, raw []byte, live bool) int64 {
	p, err := mailfmt.Parse(raw)
	if err != nil {
		return 0
	}
	st := m.sink.Store()
	chatID, err := st.UpsertChat(ctx, m.acct.ID, store.ChatInfo{RemoteID: threadKey(p), Kind: "mail_thread", Title: mailfmt.CleanSubject(p.Header.Subject)})
	if err != nil {
		return 0
	}
	ts := date
	if !p.Date.IsZero() {
		ts = p.Date
	}
	fromMe := strings.Contains(strings.ToLower(p.Header.From), strings.ToLower(m.cfg.Email))
	msgID, inserted, err := st.InsertMessage(ctx, store.Message{
		ChatID: chatID, RemoteID: "uid:" + strconv.FormatUint(uint64(uid), 10), SenderID: p.Header.From,
		SenderName: displayName(p.Header.From), IsFromMe: fromMe, TS: ts.UnixMilli(), Kind: "email", Body: p.Body.Text,
	})
	if err != nil {
		return chatID
	}
	if !fromMe && mailfmt.IsBounce(p.Header.From, p.Header.Subject) {
		why := strings.TrimSpace(p.Body.Text)
		if r := []rune(why); len(r) > 600 { // the notice, not the copy of your email it quotes
			why = string(r[:600]) + "…"
		}
		if why == "" {
			why = "The mail server sent it back."
		}
		if id, err := st.MarkBounced(ctx, chatID, ts.UnixMilli(), why); err == nil && id != 0 {
			slog.Warn("imap email bounced", "account", m.acct.ID, "message", id)
			m.sink.ChatsChanged(chatID)
		}
	}
	if !inserted {
		return chatID
	}
	meta := p.Header
	meta.Labels = labelsFor(flags)
	meta.HasBody = true
	_ = st.PutMailMeta(ctx, msgID, meta)
	body := p.Body
	for _, f := range p.Files {
		a := f.MailAttachment
		if path, err := mailfmt.SaveFile(m.sink.DataDir(), msgID, a.Name, f.Data); err == nil {
			a.Ref = "file:" + path
		}
		body.Attachments = append(body.Attachments, a)
	}
	_ = st.PutMailBody(ctx, msgID, body)
	if live && !fromMe && has(meta.Labels, "UNREAD") {
		_ = st.RecomputeMailThread(ctx, chatID)
		slog.Info("imap notify", "account", m.acct.ID, "chat", chatID, "message", msgID)
		m.sink.Notify(m.acct.ID, chatID, msgID)
	}
	return chatID
}

func has(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func displayName(from string) string {
	if i := strings.Index(from, "<"); i > 0 {
		return strings.Trim(strings.TrimSpace(from[:i]), `"`)
	}
	return from
}

// ---- actions (short-lived second connection, so the IDLE one is never interrupted) ----

func (m *Connector) threadUIDs(ctx context.Context, chatRemoteID string) (*goimap.SeqSet, error) {
	st := m.sink.Store()
	rows, err := st.DB.QueryContext(ctx, `
		SELECT m.remote_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND c.remote_id = ? AND m.remote_id LIKE 'uid:%'`, m.acct.ID, chatRemoteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	seq := new(goimap.SeqSet)
	for rows.Next() {
		var r string
		rows.Scan(&r)
		if u, err := strconv.ParseUint(strings.TrimPrefix(r, "uid:"), 10, 32); err == nil {
			seq.AddNum(uint32(u))
		}
	}
	return seq, nil
}

func (m *Connector) withInbox(ctx context.Context, fn func(*client.Client) error) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	c, err := m.dial(ctx)
	if err != nil {
		return err
	}
	defer c.Logout()
	if _, err := c.Select("INBOX", false); err != nil {
		return err
	}
	return fn(c)
}

func (m *Connector) MarkRead(ctx context.Context, chatRemoteID string) error {
	return m.SetUnread(ctx, chatRemoteID, false)
}

// MarkManyRead marks whole threads read over one connection instead of one each.
func (m *Connector) MarkManyRead(ctx context.Context, chatRemoteIDs []string) error {
	ids, err := m.sink.Store().RemoteMessageIDs(ctx, m.acct.ID, chatRemoteIDs)
	if err != nil {
		return err
	}
	var uids []uint32
	for _, id := range ids {
		if s, ok := strings.CutPrefix(id, "uid:"); ok {
			if u, err := strconv.ParseUint(s, 10, 32); err == nil {
				uids = append(uids, uint32(u))
			}
		}
	}
	if len(uids) == 0 {
		return nil
	}
	return m.withInbox(ctx, func(c *client.Client) error {
		for chunk := range slices.Chunk(uids, 500) { // servers limit how long one command may be
			seq := new(goimap.SeqSet)
			seq.AddNum(chunk...)
			if err := c.UidStore(seq, goimap.FormatFlagsOp(goimap.AddFlags, true), []interface{}{goimap.SeenFlag}, nil); err != nil {
				return err
			}
		}
		return nil
	})
}

func (m *Connector) SetUnread(ctx context.Context, chatRemoteID string, unread bool) error {
	seq, err := m.threadUIDs(ctx, chatRemoteID)
	if err != nil || seq.Empty() {
		return err
	}
	var op goimap.FlagsOp = goimap.AddFlags
	if unread {
		op = goimap.RemoveFlags
	}
	return m.withInbox(ctx, func(c *client.Client) error {
		return c.UidStore(seq, goimap.FormatFlagsOp(op, true), []interface{}{goimap.SeenFlag}, nil)
	})
}

// SetArchived moves the thread to the server's Archive folder if it has one (special-use \Archive).
func (m *Connector) SetArchived(ctx context.Context, chatRemoteID string, archived bool) error {
	if !archived {
		return nil // moving back from Archive needs the archive UIDs; local unarchive only for now
	}
	seq, err := m.threadUIDs(ctx, chatRemoteID)
	if err != nil || seq.Empty() {
		return err
	}
	return m.withInbox(ctx, func(c *client.Client) error {
		dest := specialFolder(c, goimap.ArchiveAttr, "Archive")
		if dest == "" {
			return nil
		}
		return c.UidMove(seq, dest)
	})
}

func specialFolder(c *client.Client, attr string, names ...string) string {
	ch := make(chan *goimap.MailboxInfo, 64)
	go c.List("", "*", ch)
	found := ""
	var all []string
	for mb := range ch {
		all = append(all, mb.Name)
		for _, a := range mb.Attributes {
			if a == attr && found == "" {
				found = mb.Name
			}
		}
	}
	if found != "" {
		return found
	}
	for _, n := range names {
		for _, a := range all {
			if strings.EqualFold(a, n) {
				return a
			}
		}
	}
	return ""
}

func (m *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if out.Mail == nil {
		return "", errors.New("not an email")
	}
	st := m.sink.Store()
	from := out.Mail.From
	if from == "" {
		from = m.cfg.Email
		if m.cfg.Name != "" {
			from = fmt.Sprintf("%q <%s>", m.cfg.Name, m.cfg.Email)
		}
	}
	c := mailfmt.Compose{From: from, To: out.Mail.To, Cc: out.Mail.Cc, Bcc: out.Mail.Bcc,
		Subject: out.Mail.Subject, Text: out.Mail.Text, HTML: out.Mail.HTML, Files: out.Files}
	if orig := originalOf(ctx, st, out.Mail.InReplyTo); orig != nil {
		if out.Mail.Forward {
			c.Forward = orig
		} else {
			c.Reply = orig
		}
	}
	raw, msgID, err := mailfmt.Build(c)
	if err != nil {
		return "", err
	}
	rcpts := append(append(append([]string{}, out.Mail.To...), out.Mail.Cc...), out.Mail.Bcc...)
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	if err := m.smtpSend(ctx, rcpts, raw); err != nil {
		return "", err
	}
	// New conversation: key the chat by its Message-ID so replies thread into it.
	if strings.HasPrefix(out.ChatRemoteID, "new:") && out.ChatID > 0 {
		_ = st.RekeyChat(ctx, out.ChatID, "t:"+strings.Trim(msgID, "<>"))
	}
	_ = st.PutMailMeta(ctx, out.MessageID, store.MailMeta{Subject: out.Mail.Subject, From: from, To: out.Mail.To, Cc: out.Mail.Cc, RFCID: msgID, HasBody: true})
	// Keep a copy in the server's Sent folder (Gmail does this itself; most IMAP servers don't).
	go m.appendSent(raw)
	return "sent:" + strings.Trim(msgID, "<>"), nil
}

func (m *Connector) appendSent(raw []byte) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	c, err := m.dial(ctx)
	if err != nil {
		return
	}
	defer c.Logout()
	if dest := specialFolder(c, goimap.SentAttr, "Sent", "Sent Items", "Sent Messages"); dest != "" {
		_ = c.Append(dest, []string{goimap.SeenFlag}, time.Now(), bytes.NewReader(raw))
	}
}

func (m *Connector) smtpSend(ctx context.Context, rcpts []string, raw []byte) error {
	var addrs []string
	for _, r := range rcpts {
		addr := r
		if i := strings.LastIndex(r, "<"); i >= 0 {
			addr = strings.TrimSuffix(r[i+1:], ">")
		}
		addrs = append(addrs, strings.TrimSpace(addr))
	}
	host := fmt.Sprintf("%s:%d", m.cfg.SMTPHost, m.cfg.SMTPPort)
	tc := &tls.Config{ServerName: m.cfg.SMTPHost, MinVersion: tls.VersionTLS12}
	var c *smtp.Client
	var err error
	if m.cfg.SMTPPort == 465 {
		c, err = smtp.DialTLS(host, tc)
	} else {
		c, err = smtp.DialStartTLS(host, tc)
	}
	if err != nil {
		return err
	}
	defer c.Close()
	user := m.cfg.Username
	if user == "" {
		user = m.cfg.Email
	}
	if err := c.Auth(sasl.NewPlainClient("", user, m.password(ctx))); err != nil {
		return fmt.Errorf("SMTP sign-in failed: %w", err)
	}
	if err := c.SendMail(m.cfg.Email, addrs, bytes.NewReader(raw)); err != nil {
		var se *smtp.SMTPError
		if errors.As(err, &se) && (se.Code == 421 || se.Code == 451 || se.Code == 452) {
			return &connector.RateLimitedError{RetryAfter: time.Minute, Reason: "smtp " + strconv.Itoa(se.Code)}
		}
		return err
	}
	return c.Quit()
}

func originalOf(ctx context.Context, st *store.Store, inReplyTo string) *mailfmt.Original {
	id, err := strconv.ParseInt(inReplyTo, 10, 64)
	if err != nil || id == 0 {
		return nil
	}
	meta, err := st.MailMeta(ctx, id)
	if err != nil {
		return nil
	}
	msg, err := st.Message(ctx, id)
	if err != nil {
		return nil
	}
	return &mailfmt.Original{RFCID: meta.RFCID, Refs: meta.Refs, Subject: meta.Subject, From: meta.From, Date: time.UnixMilli(msg.TS), Text: msg.Body}
}

// FetchBody: IMAP bodies are stored at sync time, so this only re-reads them.
func (m *Connector) FetchBody(ctx context.Context, messageID int64) (store.MailBody, error) {
	b, ok, err := m.sink.Store().MailBody(ctx, messageID)
	if err != nil || !ok {
		return store.MailBody{}, errors.New("message body not available")
	}
	return b, nil
}

func (m *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	if strings.HasPrefix(ref, "file:") {
		return strings.TrimPrefix(ref, "file:"), nil
	}
	return "", errors.New("attachment not available")
}

// Test checks the settings before the account is saved.
func Test(ctx context.Context, cfg Config, password string) error {
	addr := fmt.Sprintf("%s:%d", cfg.IMAPHost, cfg.IMAPPort)
	dialer := &net.Dialer{Timeout: 15 * time.Second}
	tc := &tls.Config{ServerName: cfg.IMAPHost, MinVersion: tls.VersionTLS12}
	var c *client.Client
	var err error
	if cfg.IMAPPort == 143 {
		if c, err = client.DialWithDialer(dialer, addr); err == nil {
			err = c.StartTLS(tc)
		}
	} else {
		c, err = client.DialWithDialerTLS(dialer, addr, tc)
	}
	if err != nil {
		return fmt.Errorf("can't reach %s: %w", addr, err)
	}
	defer c.Logout()
	user := cfg.Username
	if user == "" {
		user = cfg.Email
	}
	if err := c.Login(user, password); err != nil {
		return fmt.Errorf("sign-in failed: %w", err)
	}
	return nil
}
