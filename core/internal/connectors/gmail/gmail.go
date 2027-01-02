// Package gmail syncs Gmail / Google Workspace accounts through the Gmail API.
//
// Speed: one Cloud Pub/Sub subscription receives Gmail's push notifications for every account;
// on a ping we fetch only the delta (history.list). Without Pub/Sub we poll the delta every 20 s.
package gmail

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/mail"
	"net/url"
	"strconv"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"

	"golang.org/x/oauth2"
)

const metaHeaders = "metadataHeaders=From&metadataHeaders=To&metadataHeaders=Cc&metadataHeaders=Subject" +
	"&metadataHeaders=Message-ID&metadataHeaders=References&metadataHeaders=Reply-To&metadataHeaders=Date"

// Factory returns the engine factory for "gmail" accounts; all of them share one Hub (Pub/Sub puller).
func Factory(hub *Hub) func(store.Account, connector.Sink) (connector.Connector, error) {
	return func(a store.Account, s connector.Sink) (connector.Connector, error) {
		return &Connector{acct: a, sink: s, hub: hub, wake: make(chan struct{}, 1)}, nil
	}
}

type Connector struct {
	acct store.Account
	sink connector.Sink
	hub  *Hub
	ts   oauth2.TokenSource
	c    *client
	wake    chan struct{}
	stop    context.CancelFunc
	watched atomic.Bool // Gmail push registered for this mailbox
	mu   sync.Mutex // serializes sync and send so a sent message is never inserted twice
}

func (g *Connector) Network() string { return "gmail" }

func (g *Connector) Start(ctx context.Context) error {
	st := g.sink.Store()
	app, err := LoadApp(ctx, st)
	if err != nil {
		g.sink.AccountState(g.acct.ID, "needs_login", err.Error())
		return nil
	}
	refresh, _ := st.Secret(ctx, g.acct.ID, "refresh_token")
	if refresh == "" {
		g.sink.AccountState(g.acct.ID, "needs_login", "Sign in to Google again")
		return nil
	}
	g.ts = tokenSource(app, refresh)
	g.c = newClient(g.ts)
	ctx, cancel := context.WithCancel(ctx)
	g.stop = cancel
	g.hub.register(g)
	go g.loop(ctx)
	return nil
}

func (g *Connector) Stop() {
	g.hub.unregister(g)
	if g.stop != nil {
		g.stop()
	}
}

// Refresh is called by the Pub/Sub puller when Gmail says this mailbox changed.
func (g *Connector) Refresh() {
	select {
	case g.wake <- struct{}{}:
	default:
	}
}

func (g *Connector) loop(ctx context.Context) {
	st := g.sink.Store()
	if hid, _ := st.SyncState(ctx, g.acct.ID, "history_id"); hid == "" {
		g.sink.AccountState(g.acct.ID, "connecting", "Importing the last 30 days…")
		if err := g.initialSync(ctx); err != nil {
			g.fail(ctx, err)
			if ctx.Err() != nil {
				return
			}
		}
	}
	g.sink.AccountState(g.acct.ID, "connected", "")
	go g.backfillThreads(ctx)
	go g.recheckSent(ctx)
	var lastWatch time.Time
	for ctx.Err() == nil {
		if err := g.incrementalSync(ctx); err != nil {
			g.fail(ctx, err)
		} else {
			g.sink.AccountState(g.acct.ID, "connected", "")
		}
		// Register push until it sticks, then renew daily (Gmail watches expire after 7 days).
		if !g.watched.Load() || time.Since(lastWatch) > 24*time.Hour {
			if g.hub.ensureWatch(ctx, g) {
				lastWatch = time.Now()
			}
		}
		interval := 20 * time.Second
		if g.watched.Load() && g.hub.pushActive() {
			interval = time.Minute // safety net: Gmail sometimes delays or drops a push; one cheap history call per minute catches it
		}
		timer := time.NewTimer(interval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-g.wake:
			timer.Stop()
		case <-timer.C:
		}
	}
}

func (g *Connector) fail(ctx context.Context, err error) {
	if isStatus(err, 401) || isStatus(err, 400) && strings.Contains(err.Error(), "invalid_grant") {
		g.sink.AccountState(g.acct.ID, "needs_login", "Google sign-in expired — sign in again")
		return
	}
	if rl, ok := connector.AsRateLimited(err); ok {
		timer := time.NewTimer(rl.RetryAfter)
		select {
		case <-ctx.Done():
		case <-timer.C:
		}
		timer.Stop()
		return
	}
	slog.Warn("gmail sync", "account", g.acct.ID, "err", err)
	g.sink.AccountState(g.acct.ID, "error", "Can't reach Gmail right now; retrying")
}

// ---- sync ----

func (g *Connector) initialSync(ctx context.Context) error {
	var p profile
	if err := g.c.get(ctx, "profile", &p); err != nil {
		return err
	}
	days := 30
	q := url.QueryEscape(fmt.Sprintf("newer_than:%dd -in:spam -in:trash", days))
	var threadIDs []string
	page := ""
	for len(threadIDs) < 3000 {
		var res struct {
			Threads []struct {
				ID string `json:"id"`
			} `json:"threads"`
			NextPageToken string `json:"nextPageToken"`
		}
		path := "threads?maxResults=500&q=" + q
		if page != "" {
			path += "&pageToken=" + page
		}
		if err := g.c.get(ctx, path, &res); err != nil {
			return err
		}
		for _, t := range res.Threads {
			threadIDs = append(threadIDs, t.ID)
		}
		if res.NextPageToken == "" {
			break
		}
		page = res.NextPageToken
	}
	// Fetch thread metadata with bounded concurrency (Gmail allows ~250 quota units/s per user).
	// 3 in flight keeps us well under Gmail's per-user quota (threads.get = 10 units).
	sem := make(chan struct{}, 3)
	var wg sync.WaitGroup
	var mu sync.Mutex
	for _, id := range threadIDs {
		if ctx.Err() != nil {
			break
		}
		sem <- struct{}{}
		wg.Add(1)
		go func(id string) {
			defer wg.Done()
			defer func() { <-sem }()
			var t struct {
				Messages []message `json:"messages"`
			}
			if err := g.getWithRetry(ctx, "threads/"+id+"?format=metadata&"+metaHeaders, &t); err != nil {
				slog.Warn("gmail import thread", "account", g.acct.ID, "err", err)
				return
			}
			mu.Lock()
			var chatID int64
			for i := range t.Messages {
				if cid := g.ingest(ctx, &t.Messages[i], false, false); cid > 0 {
					chatID = cid
				}
			}
			if chatID > 0 {
				_ = g.sink.Store().RecomputeMailThread(ctx, chatID)
			}
			mu.Unlock()
		}(id)
	}
	wg.Wait()
	return g.sink.Store().SetSyncState(ctx, g.acct.ID, "history_id", p.HistoryID)
}

func (g *Connector) incrementalSync(ctx context.Context) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	st := g.sink.Store()
	start, _ := st.SyncState(ctx, g.acct.ID, "history_id")
	if start == "" {
		return g.initialSync(ctx)
	}
	page, latest := "", start
	touched := map[int64]bool{}
	threads := map[string]bool{} // threads that got a new message: make sure every earlier message is here too
	for {
		path := "history?maxResults=500&startHistoryId=" + start +
			"&historyTypes=messageAdded&historyTypes=messageDeleted&historyTypes=labelAdded&historyTypes=labelRemoved"
		if page != "" {
			path += "&pageToken=" + page
		}
		var h historyList
		if err := g.c.get(ctx, path, &h); err != nil {
			if isStatus(err, 404) { // history too old: start over
				_ = st.SetSyncState(ctx, g.acct.ID, "history_id", "")
				return g.initialSync(ctx)
			}
			return err
		}
		for _, rec := range h.History {
			for _, a := range rec.MessagesAdded {
				var m message
				if err := g.getWithRetry(ctx, "messages/"+a.Message.ID+"?format=metadata&"+metaHeaders, &m); err != nil {
					if isStatus(err, 404) {
						continue
					}
					return err
				}
				if chat := g.ingest(ctx, &m, true, false); chat > 0 {
					touched[chat] = true
					threads[m.ThreadID] = true
				}
			}
			for _, lists := range [][]struct{ Message message }{rec.LabelsAdded, rec.LabelsRemoved} {
				for _, l := range lists {
					if msgID, chatID, err := st.MessageByRemote(ctx, g.acct.ID, l.Message.ID); err == nil {
						_ = st.SetMailLabels(ctx, msgID, l.Message.LabelIDs)
						touched[chatID] = true
					}
				}
			}
			for _, d := range rec.MessagesDeleted {
				if msgID, chatID, err := st.MessageByRemote(ctx, g.acct.ID, d.Message.ID); err == nil {
					_, _ = st.DB.ExecContext(ctx, `DELETE FROM messages WHERE id = ?`, msgID)
					touched[chatID] = true
				}
			}
		}
		if h.HistoryID != "" {
			latest = h.HistoryID
		}
		if h.NextPageToken == "" {
			break
		}
		page = h.NextPageToken
	}
	recomputed := map[int64]bool{}
	for tid := range threads {
		cid, err := g.fetchThread(ctx, tid)
		if err != nil {
			slog.Warn("gmail thread", "account", g.acct.ID, "err", err)
		} else if cid > 0 {
			recomputed[cid] = true
		}
	}
	ids := make([]int64, 0, len(touched))
	for id := range touched {
		if !recomputed[id] {
			_ = st.RecomputeMailThread(ctx, id)
		}
		ids = append(ids, id)
	}
	if len(ids) > 0 {
		slog.Info("gmail synced changes", "account", g.acct.ID, "threads", len(ids))
		g.sink.ChatsChanged(ids...)
	}
	return st.SetSyncState(ctx, g.acct.ID, "history_id", latest)
}

// fetchThread stores every message of a Gmail thread (already-stored ones are skipped), so a reply
// to an old conversation shows the whole conversation, like Gmail and Apple Mail do.
func (g *Connector) fetchThread(ctx context.Context, threadID string) (int64, error) {
	var t struct {
		Messages []message `json:"messages"`
	}
	if err := g.getWithRetry(ctx, "threads/"+threadID+"?format=metadata&"+metaHeaders, &t); err != nil {
		if isStatus(err, 404) {
			return 0, nil
		}
		return 0, err
	}
	var chatID int64
	for i := range t.Messages {
		if cid := g.ingest(ctx, &t.Messages[i], false, false); cid > 0 {
			chatID = cid
		}
	}
	if chatID > 0 {
		_ = g.sink.Store().RecomputeMailThread(ctx, chatID)
	}
	return chatID, nil
}

// backfillThreads runs once per account: threads imported before whole-thread fetching existed may
// be missing their older messages. Slow and gentle (one thread at a time) so it never competes with live mail.
func (g *Connector) backfillThreads(ctx context.Context) {
	st := g.sink.Store()
	if v, _ := st.SyncState(ctx, g.acct.ID, "threads_backfilled"); v == "1" {
		return
	}
	rows, err := st.DB.QueryContext(ctx, `SELECT id, remote_id FROM chats WHERE account_id = ? AND kind = 'mail_thread' ORDER BY last_ts DESC`, g.acct.ID)
	if err != nil {
		slog.Warn("gmail backfill", "account", g.acct.ID, "err", err)
		return
	}
	type chat struct {
		id  int64
		rid string
	}
	var list []chat
	for rows.Next() {
		var c chat
		if rows.Scan(&c.id, &c.rid) == nil {
			list = append(list, c)
		}
	}
	rows.Close()
	var changed []int64
	for i, c := range list {
		if ctx.Err() != nil {
			return
		}
		g.mu.Lock()
		before := st.MessageCount(ctx, c.id)
		_, err := g.fetchThread(ctx, c.rid)
		after := st.MessageCount(ctx, c.id)
		if after != before {
			changed = append(changed, c.id)
		}
		g.mu.Unlock()
		if err != nil {
			slog.Warn("gmail backfill", "account", g.acct.ID, "err", err)
			return // try again next launch
		}
		if len(changed) >= 20 || (i == len(list)-1 && len(changed) > 0) {
			g.sink.ChatsChanged(changed...)
			changed = nil
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(150 * time.Millisecond):
		}
	}
	slog.Info("gmail backfill done", "account", g.acct.ID, "threads", len(list))
	_ = st.SetSyncState(ctx, g.acct.ID, "threads_backfilled", "1")
}

func has(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func splitAddrs(s string) []string {
	if s == "" {
		return nil
	}
	list, err := mail.ParseAddressList(s)
	if err != nil {
		return []string{s}
	}
	out := make([]string, 0, len(list))
	for _, a := range list {
		out = append(out, a.String())
	}
	return out
}

func displayName(from string) string {
	if a, err := mail.ParseAddress(from); err == nil {
		if a.Name != "" {
			return a.Name
		}
		return a.Address
	}
	return from
}

// ingest stores one Gmail message (metadata form). Returns the chat id, or 0 if skipped.
func (g *Connector) ingest(ctx context.Context, m *message, live, recompute bool) int64 {
	// Spam, Trash and Drafts are kept too (they show in their own folders, never in the inbox,
	// and never notify — only INBOX mail does).
	st := g.sink.Store()
	subject := m.header("Subject")
	chatID, err := st.UpsertChat(ctx, g.acct.ID, store.ChatInfo{RemoteID: m.ThreadID, Kind: "mail_thread", Title: mailfmt.CleanSubject(subject)})
	if err != nil {
		return 0
	}
	ts, _ := strconv.ParseInt(m.InternalDate, 10, 64)
	from := m.header("From")
	fromMe := has(m.LabelIDs, "SENT") || has(m.LabelIDs, "DRAFT")
	snippet := htmlUnescape(m.Snippet)
	msgID, inserted, err := st.InsertMessage(ctx, store.Message{
		ChatID: chatID, RemoteID: m.ID, SenderID: from, SenderName: displayName(from),
		IsFromMe: fromMe, TS: ts, Kind: "email", Body: snippet,
	})
	if err != nil {
		return 0
	}
	if !fromMe && mailfmt.IsBounce(from, subject) {
		g.bounced(ctx, chatID, ts, snippet)
	}
	if !inserted {
		if id, _, err := st.MessageByRemote(ctx, g.acct.ID, m.ID); err == nil {
			_ = st.SetMailLabels(ctx, id, m.LabelIDs)
		}
		if recompute {
			_ = st.RecomputeMailThread(ctx, chatID)
		}
		if live && !fromMe {
			slog.Info("gmail skip notify already stored", "account", g.acct.ID, "chat", chatID, "remote", m.ID, "labels", strings.Join(m.LabelIDs, ","))
		}
		return chatID
	}
	_ = st.PutMailMeta(ctx, msgID, store.MailMeta{
		Subject: subject, From: from, To: splitAddrs(m.header("To")), Cc: splitAddrs(m.header("Cc")),
		ReplyTo: m.header("Reply-To"), Labels: m.LabelIDs, Snippet: snippet,
		RFCID: m.header("Message-ID"), Refs: m.header("References"),
	})
	notify := shouldNotify(live, fromMe, m.LabelIDs)
	if recompute || notify {
		_ = st.RecomputeMailThread(ctx, chatID)
	}
	if notify {
		slog.Info("gmail notify", "account", g.acct.ID, "chat", chatID, "message", msgID, "labels", strings.Join(m.LabelIDs, ","))
		g.sink.Notify(g.acct.ID, chatID, msgID)
	} else if live && !fromMe {
		slog.Info("gmail skip notify", "account", g.acct.ID, "chat", chatID, "message", msgID, "labels", strings.Join(m.LabelIDs, ","))
	}
	return chatID
}

// bounced: the mail server sent back "your email didn't arrive". Gmail puts that notice in the same
// thread, so flag your email there with the server's own words (shown in full under the email).
func (g *Connector) bounced(ctx context.Context, chatID, ts int64, why string) {
	st := g.sink.Store()
	why = strings.TrimSpace(why)
	if why == "" {
		why = "The mail server sent it back."
	}
	id, err := st.MarkBounced(ctx, chatID, ts, why)
	if err != nil || id == 0 {
		return
	}
	slog.Warn("gmail email bounced", "account", g.acct.ID, "message", id, "reason", why)
	g.sink.ChatsChanged(chatID)
}

// Move puts a whole thread in the inbox ("Not Junk" / out of Trash), Junk or Trash, like Apple Mail,
// then re-reads it so Frequency's folders match Gmail right away.
func (g *Connector) Move(ctx context.Context, threadID, to string) error {
	if g.c == nil {
		return errors.New("Gmail isn't signed in")
	}
	var err error
	switch to {
	case "inbox":
		_ = g.c.post(ctx, "threads/"+threadID+"/untrash", map[string]any{}, nil) // no-op if it wasn't in Trash
		err = g.modifyThread(ctx, threadID, []string{"INBOX"}, []string{"SPAM"})
	case "spam":
		err = g.modifyThread(ctx, threadID, []string{"SPAM"}, []string{"INBOX"})
	case "trash":
		err = g.c.post(ctx, "threads/"+threadID+"/trash", map[string]any{}, nil)
	default:
		return errors.New("unknown folder " + to)
	}
	if err != nil {
		slog.Warn("gmail move", "account", g.acct.ID, "to", to, "err", err)
		return err
	}
	slog.Info("gmail move", "account", g.acct.ID, "to", to)
	_, err = g.fetchThread(ctx, threadID)
	return err
}

// LoadFolder fetches the newest threads in a Gmail folder (SPAM, TRASH, DRAFT, SENT…) when you open
// it, so folders cost nothing until looked at. Returns how many threads Gmail listed.
func (g *Connector) LoadFolder(ctx context.Context, label string) (int, error) {
	if g.c == nil {
		return 0, errors.New("Gmail isn't signed in")
	}
	var res struct {
		Threads []struct {
			ID string `json:"id"`
		} `json:"threads"`
	}
	q := url.Values{"labelIds": {label}, "maxResults": {"30"}, "includeSpamTrash": {"true"}}
	if err := g.getWithRetry(ctx, "threads?"+q.Encode(), &res); err != nil {
		slog.Warn("gmail folder", "account", g.acct.ID, "folder", label, "err", err)
		return 0, err
	}
	ids := make([]int64, 0, len(res.Threads))
	for _, t := range res.Threads {
		id, err := g.fetchThread(ctx, t.ID)
		if err != nil {
			slog.Warn("gmail folder", "account", g.acct.ID, "folder", label, "err", err)
			return len(ids), err
		}
		if id > 0 {
			ids = append(ids, id)
		}
	}
	slog.Info("gmail folder", "account", g.acct.ID, "folder", label, "threads", len(res.Threads))
	if len(ids) > 0 {
		g.sink.ChatsChanged(ids...)
	}
	return len(res.Threads), nil
}

// recheckSent runs once per start: re-reads the threads of emails you sent in the last day, so a
// "didn't arrive" notice that came in while Frequency was closed still gets flagged.
func (g *Connector) recheckSent(ctx context.Context) {
	st := g.sink.Store()
	threads, err := st.RecentSentThreads(ctx, g.acct.ID, time.Now().Add(-24*time.Hour).UnixMilli())
	if err != nil || len(threads) == 0 {
		return
	}
	for _, t := range threads {
		g.mu.Lock()
		_, err := g.fetchThread(ctx, t)
		g.mu.Unlock()
		if err != nil {
			slog.Warn("gmail sent check", "account", g.acct.ID, "err", err)
			return
		}
	}
	slog.Info("gmail sent check", "account", g.acct.ID, "threads", len(threads))
	ids, statuses, _ := st.RecentSentEmails(ctx, g.acct.ID, time.Now().Add(-24*time.Hour).UnixMilli())
	for i, id := range ids {
		meta, err := st.MailMeta(ctx, id)
		if err != nil {
			continue
		}
		all := append(append(append([]string{}, meta.To...), meta.Cc...), meta.Bcc...)
		slog.Info("gmail sent email", "account", g.acct.ID, "message", id, "status", statuses[i],
			"recipients", len(all), "domains", mailfmt.Domains(all), "labels", strings.Join(meta.Labels, ","))
	}
}

// shouldNotify: every live incoming unread INBOX email notifies, regardless of Gmail category tabs
// (CATEGORY_UPDATES, CATEGORY_SOCIAL, etc.) because Frequency puts all INBOX mail in one inbox.
func shouldNotify(live, fromMe bool, labels []string) bool {
	if !live || fromMe {
		return false
	}
	if has(labels, "SPAM") || has(labels, "TRASH") {
		return false
	}
	return has(labels, "INBOX") && has(labels, "UNREAD")
}

var snippetReplacer = strings.NewReplacer("&#39;", "'", "&quot;", `"`, "&amp;", "&", "&lt;", "<", "&gt;", ">")

func htmlUnescape(s string) string {
	return snippetReplacer.Replace(s)
}

// ---- actions ----

func (g *Connector) modifyThread(ctx context.Context, threadID string, add, remove []string) error {
	if g.c == nil {
		return errors.New("not signed in")
	}
	body := map[string]any{}
	if len(add) > 0 {
		body["addLabelIds"] = add
	}
	if len(remove) > 0 {
		body["removeLabelIds"] = remove
	}
	return g.c.post(ctx, "threads/"+threadID+"/modify", body, nil)
}

func (g *Connector) MarkRead(ctx context.Context, threadID string) error {
	return g.modifyThread(ctx, threadID, nil, []string{"UNREAD"})
}

// MarkManyRead marks whole threads read, 1000 emails per request (Gmail's limit for batchModify).
func (g *Connector) MarkManyRead(ctx context.Context, threadIDs []string) error {
	if g.c == nil {
		return errors.New("not signed in")
	}
	ids, err := g.sink.Store().RemoteMessageIDs(ctx, g.acct.ID, threadIDs)
	if err != nil {
		return err
	}
	for chunk := range slices.Chunk(ids, 1000) {
		if err := g.c.post(ctx, "messages/batchModify", map[string]any{"ids": chunk, "removeLabelIds": []string{"UNREAD"}}, nil); err != nil {
			return err
		}
	}
	return nil
}

func (g *Connector) SetUnread(ctx context.Context, threadID string, unread bool) error {
	if unread {
		return g.modifyThread(ctx, threadID, []string{"UNREAD"}, nil)
	}
	return g.MarkRead(ctx, threadID)
}

func (g *Connector) SetArchived(ctx context.Context, threadID string, archived bool) error {
	if archived {
		return g.modifyThread(ctx, threadID, nil, []string{"INBOX"})
	}
	return g.modifyThread(ctx, threadID, []string{"INBOX"}, nil)
}

// Send delivers an email. Replies stay in their Gmail thread.
func (g *Connector) Send(ctx context.Context, out connector.Outgoing) (string, error) {
	if g.c == nil {
		return "", errors.New("Gmail isn't signed in")
	}
	if out.Mail == nil {
		return "", errors.New("not an email")
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	st := g.sink.Store()
	from := normalizeFrom(out.Mail.From)
	if from == "" {
		from = g.acct.RemoteID
	}
	c := mailfmt.Compose{From: from, To: out.Mail.To, Cc: out.Mail.Cc, Bcc: out.Mail.Bcc,
		Subject: out.Mail.Subject, Text: out.Mail.Text, HTML: out.Mail.HTML, Files: out.Files}
	threadID := ""
	if !strings.HasPrefix(out.ChatRemoteID, "new:") {
		threadID = out.ChatRemoteID
	}
	if orig := original(ctx, st, out.Mail.InReplyTo); orig != nil {
		if out.Mail.Forward {
			c.Forward = orig
			threadID = ""
		} else {
			c.Reply = orig
		}
	}
	raw, _, err := mailfmt.Build(c)
	if err != nil {
		return "", err
	}
	body := map[string]any{"raw": base64.RawURLEncoding.EncodeToString(raw)}
	if threadID != "" {
		body["threadId"] = threadID
	}
	if err := out.GoingOut(); err != nil {
		return "", err
	}
	var res message
	if err := g.c.post(ctx, "messages/send", body, &res); err != nil {
		slog.Warn("gmail send", "account", g.acct.ID, "err", err)
		return "", err
	}
	// Counts and domains only (no addresses): enough to spot "sent to nobody" or a typo'd domain.
	slog.Info("gmail send", "account", g.acct.ID, "to", len(c.To), "cc", len(c.Cc), "bcc", len(c.Bcc),
		"domains", mailfmt.Domains(append(append(append([]string{}, c.To...), c.Cc...), c.Bcc...)),
		"reply", threadID != "", "labels", strings.Join(res.LabelIDs, ","))
	// New conversation: adopt Gmail's thread id so later replies land in the same chat.
	if threadID == "" && out.ChatID > 0 {
		if err := st.RekeyChat(ctx, out.ChatID, res.ThreadID); err != nil {
			slog.Warn("gmail rekey", "err", err)
		}
	}
	_ = st.SetMessageStatus(ctx, out.MessageID, "sent", res.ID, "", 0)
	_ = st.SetMailLabels(ctx, out.MessageID, res.LabelIDs)
	return res.ID, nil
}

// original loads what a reply/forward quotes. inReplyTo is our local message id.
func original(ctx context.Context, st *store.Store, inReplyTo string) *mailfmt.Original {
	id, err := strconv.ParseInt(inReplyTo, 10, 64)
	if err != nil || id == 0 {
		return nil
	}
	meta, err := st.MailMeta(ctx, id)
	if err != nil {
		return nil
	}
	m, err := st.Message(ctx, id)
	if err != nil {
		return nil
	}
	text := m.Body
	if b, ok, _ := st.MailBody(ctx, id); ok && b.Text != "" {
		text = b.Text
	}
	return &mailfmt.Original{RFCID: meta.RFCID, Refs: meta.Refs, Subject: meta.Subject, From: meta.From,
		Date: time.UnixMilli(m.TS), Text: text}
}

// FetchBody downloads the full message when you open it (bodies aren't synced up front — keeps sync fast and the DB small).
func (g *Connector) FetchBody(ctx context.Context, messageID int64) (store.MailBody, error) {
	if g.c == nil {
		return store.MailBody{}, errors.New("not signed in")
	}
	m, err := g.sink.Store().Message(ctx, messageID)
	if err != nil {
		return store.MailBody{}, err
	}
	var full message
	if err := g.c.get(ctx, "messages/"+m.RemoteID+"?format=full", &full); err != nil {
		return store.MailBody{}, err
	}
	var b store.MailBody
	walkParts(&full.Payload, &b)
	if b.Text == "" && b.HTML != "" {
		b.Text = mailfmt.HTMLToText(b.HTML)
	}
	return b, nil
}

func walkParts(p *part, b *store.MailBody) {
	if len(p.Parts) > 0 {
		for i := range p.Parts {
			walkParts(&p.Parts[i], b)
		}
		return
	}
	disp := ""
	cid := ""
	charset := ""
	for _, h := range p.Headers {
		switch strings.ToLower(h.Name) {
		case "content-disposition":
			disp = strings.ToLower(h.Value)
		case "content-id":
			cid = strings.Trim(h.Value, "<> ")
		case "content-type":
			if i := strings.Index(strings.ToLower(h.Value), "charset="); i >= 0 {
				charset = strings.Trim(strings.SplitN(h.Value[i+8:], ";", 2)[0], `" `)
			}
		}
	}
	if p.Body.AttachmentID != "" || (p.Filename != "" && !strings.HasPrefix(p.MimeType, "text/")) {
		b.Attachments = append(b.Attachments, store.MailAttachment{
			Name: p.Filename, Mime: p.MimeType, Size: p.Body.Size, Ref: p.Body.AttachmentID,
			Inline: strings.HasPrefix(disp, "inline") || cid != "", CID: cid,
		})
		return
	}
	data, err := decodeB64URL(p.Body.Data)
	if err != nil {
		return
	}
	text := decodeCharset(data, charset)
	switch p.MimeType {
	case "text/plain":
		if b.Text == "" && !strings.HasPrefix(disp, "attachment") {
			b.Text = text
		}
	case "text/html":
		if b.HTML == "" {
			b.HTML = text
		}
	}
}

func decodeB64URL(s string) ([]byte, error) {
	return base64.RawURLEncoding.DecodeString(strings.TrimRight(s, "="))
}

func (g *Connector) FetchAttachment(ctx context.Context, messageID int64, ref, name string) (string, error) {
	m, err := g.sink.Store().Message(ctx, messageID)
	if err != nil {
		return "", err
	}
	var res struct {
		Data string `json:"data"`
	}
	if err := g.c.get(ctx, "messages/"+m.RemoteID+"/attachments/"+ref, &res); err != nil {
		return "", err
	}
	data, err := decodeB64URL(res.Data)
	if err != nil {
		return "", err
	}
	return mailfmt.SaveFile(g.sink.DataDir(), messageID, name, data)
}

// normalizeFrom turns a From header (including unquoted display names with commas or dots)
// into a valid RFC 5322 address string so mailfmt.Build never corrupts the From header.
func normalizeFrom(from string) string {
	from = strings.TrimSpace(from)
	if from == "" {
		return ""
	}
	if a, err := mail.ParseAddress(from); err == nil {
		if a.Name == "" {
			return a.Address
		}
		return a.String()
	}
	if lt := strings.LastIndex(from, "<"); lt >= 0 {
		if gt := strings.LastIndex(from, ">"); gt > lt {
			addr := strings.TrimSpace(from[lt+1 : gt])
			if a, err := mail.ParseAddress(addr); err == nil {
				name := strings.Trim(strings.TrimSpace(from[:lt]), `"`)
				return (&mail.Address{Name: name, Address: a.Address}).String()
			}
		}
	}
	return from
}

// SendAs lists the addresses this account can send from, with Gmail's own signatures.
// Aliases still waiting for verification are left out: Gmail would refuse the send, and offering
// them in the From picker would only promise something that cannot work.
func (g *Connector) SendAs(ctx context.Context) ([]SendAs, error) {
	if g.c == nil {
		return nil, errors.New("not signed in")
	}
	var res struct {
		SendAs []SendAs `json:"sendAs"`
	}
	if err := g.getWithRetry(ctx, "settings/sendAs", &res); err != nil {
		return nil, err
	}
	usable := make([]SendAs, 0, len(res.SendAs))
	domains := make([]string, 0, len(res.SendAs))
	for _, s := range res.SendAs {
		s.SendAsEmail = strings.TrimSpace(s.SendAsEmail)
		if s.SendAsEmail == "" || strings.EqualFold(strings.TrimSpace(s.VerificationStatus), "pending") {
			continue
		}
		usable = append(usable, s)
		// Domains only (never full addresses): enough to confirm a send-as alias reached the app.
		if at := strings.LastIndex(s.SendAsEmail, "@"); at >= 0 {
			domains = append(domains, strings.ToLower(s.SendAsEmail[at+1:]))
		}
	}
	slog.Info("gmail sendAs", "account", g.acct.ID, "count", len(usable),
		"skipped_pending", len(res.SendAs)-len(usable), "domains", strings.Join(domains, ","))
	return usable, nil
}

func (g *Connector) watch(ctx context.Context, topic string) error {
	return g.c.post(ctx, "watch", map[string]any{"topicName": topic, "labelFilterBehavior": "exclude", "labelIds": []string{"SPAM"}}, nil)
}

func decodeCharset(data []byte, charset string) string {
	cs := strings.ToLower(charset)
	if cs == "" || cs == "utf-8" || cs == "us-ascii" || cs == "utf8" {
		return string(data)
	}
	if r, err := charsetReader(cs, data); err == nil {
		return r
	}
	return string(data)
}

var _ = json.Marshal

// getWithRetry backs off on Gmail's per-user rate limit instead of dropping the request.
func (g *Connector) getWithRetry(ctx context.Context, path string, out any) error {
	wait := 2 * time.Second
	for attempt := 0; ; attempt++ {
		err := g.c.get(ctx, path, out)
		rl, limited := connector.AsRateLimited(err)
		if !limited || attempt >= 6 {
			return err
		}
		if rl.RetryAfter > 0 && rl.RetryAfter < wait {
			wait = rl.RetryAfter
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
		wait = min(wait*2, time.Minute)
	}
}
