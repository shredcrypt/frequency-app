package engine

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/connectors/gmail"
	"frequency/core/internal/connectors/imap"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/ratelimit"
	"frequency/core/internal/store"
)

// handleMail serves the Mail methods. ok=false means "not a mail method".
func (e *Engine) handleMail(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "mail.send":
		res, err := e.mailSend(ctx, params)
		return res, true, err

	case "mail.move": // Not Junk / Move to Junk / Move to Trash
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			To     string `json:"to"` // inbox, spam, trash
		}](params)
		if err != nil {
			return nil, true, err
		}
		chat, err := e.store.Chat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		mv, ok := e.connector(chat.AccountID).(interface {
			Move(context.Context, string, string) error
		})
		if !ok || chat.Kind != "mail_thread" || strings.HasPrefix(chat.RemoteID, "new:") {
			return nil, true, errors.New("only Gmail emails can be moved between folders for now")
		}
		if err := mv.Move(ctx, chat.RemoteID, p.To); err != nil {
			return nil, true, err
		}
		_ = e.store.RecomputeMailThread(ctx, chat.ID)
		e.ChatsChanged(chat.ID)
		return nil, true, nil

	case "mail.loadFolder": // you opened Spam/Trash/Drafts/Sent: fetch its newest threads now
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Folder    string `json:"folder"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fl, ok := e.connector(p.AccountID).(interface {
			LoadFolder(context.Context, string) (int, error)
		})
		if !ok {
			return map[string]any{"threads": 0}, true, nil // IMAP: shows what's already synced
		}
		n, err := fl.LoadFolder(ctx, p.Folder)
		return map[string]any{"threads": n}, true, err

	case "mail.body":
		p, err := decode[struct {
			MessageID int64 `json:"message_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		res, err := e.mailBody(ctx, p.MessageID)
		return res, true, err

	case "mail.attachment":
		p, err := decode[struct {
			MessageID int64  `json:"message_id"`
			Ref       string `json:"ref"`
			Name      string `json:"name"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		m, err := e.store.Message(ctx, p.MessageID)
		if err != nil {
			return nil, true, err
		}
		chat, _ := e.store.Chat(ctx, m.ChatID)
		af, ok := e.connector(chat.AccountID).(connector.AttachmentFetcher)
		if !ok {
			return nil, true, errors.New("this account can't download attachments")
		}
		path, err := af.FetchAttachment(ctx, p.MessageID, p.Ref, p.Name)
		return map[string]string{"path": path}, true, err

	case "gmail.getApp":
		app, err := gmail.LoadApp(ctx, e.store)
		configured := err == nil
		_, pubsub, _ := e.store.Setting(ctx, "gmail.pubsub")
		return map[string]any{"configured": configured, "client_id": app.ClientID, "project_id": app.ProjectID,
			"pubsub": pubsub}, true, nil

	case "gmail.setApp":
		p, err := decode[gmail.OAuthApp](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, gmail.SaveApp(ctx, e.store, p)

	case "gmail.beginAuth":
		p, err := decode[struct {
			PubSub    bool   `json:"pubsub"`
			LoginHint string `json:"login_hint"`
			Space     string `json:"space"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		app, err := gmail.LoadApp(ctx, e.store)
		if err != nil {
			return nil, true, err
		}
		url, done, err := gmail.BeginAuth(context.Background(), app, p.PubSub, p.LoginHint)
		if err != nil {
			return nil, true, err
		}
		go e.finishGmailAuth(app, done, p.Space)
		return map[string]string{"url": url}, true, nil

	case "gmail.setupPubSub":
		p, err := decode[struct {
			AccountID int64 `json:"account_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		app, err := gmail.LoadApp(ctx, e.store)
		if err != nil {
			return nil, true, err
		}
		if app.ProjectID == "" {
			return nil, true, errors.New("add your Google Cloud project ID in Google setup first")
		}
		return nil, true, e.Gmail.SetupPubSub(ctx, e.Gmail.Connector(p.AccountID), app.ProjectID)

	case "gmail.status":
		return e.Gmail.Status(), true, nil

	case "gmail.sendAs":
		p, err := decode[struct {
			AccountID int64 `json:"account_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		var g *gmail.Connector
		if e.Gmail != nil {
			g = e.Gmail.Connector(p.AccountID)
		}
		if g == nil {
			acct, aerr := e.store.Account(ctx, p.AccountID)
			if aerr != nil {
				return nil, true, aerr
			}
			if acct.Network != "gmail" {
				return []gmail.SendAs{}, true, nil
			}
			if acct.Enabled && (acct.State == "" || acct.State == "connecting") {
				for i := 0; i < 10 && g == nil && ctx.Err() == nil; i++ {
					time.Sleep(50 * time.Millisecond)
					if e.Gmail != nil {
						g = e.Gmail.Connector(p.AccountID)
					}
				}
			}
			if g == nil {
				return nil, true, errors.New(firstNonEmpty(acct.StateDetail, "Gmail account isn't signed in or connected yet"))
			}
		}
		list, err := g.SendAs(ctx)
		return list, true, err

	case "imap.add":
		p, err := decode[struct {
			imap.Config
			Password string `json:"password"`
			Space    string `json:"space"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		p.Email = strings.ToLower(strings.TrimSpace(p.Email))
		if p.IMAPPort == 0 {
			p.IMAPPort = 993
		}
		if p.SMTPPort == 0 {
			p.SMTPPort = 587
		}
		tctx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		if err := imap.Test(tctx, p.Config, p.Password); err != nil {
			return nil, true, err
		}
		id, err := e.store.UpsertAccount(ctx, "imap", p.Email, firstNonEmpty(p.Name, p.Email))
		if err != nil {
			return nil, true, err
		}
		cfg, _ := json.Marshal(p.Config)
		_ = e.store.SetAccountConfig(ctx, id, string(cfg))
		_ = e.store.SetSecret(ctx, id, "password", p.Password)
		if p.Space != "" {
			_ = e.store.SetAccountSpace(ctx, id, p.Space)
		}
		a, _ := e.store.Account(ctx, id)
		e.startAccount(context.Background(), a)
		_ = e.ui.Emit("accounts_changed", map[string]any{})
		return a, true, nil

	case "accounts.remove":
		p, err := decode[struct {
			AccountID int64 `json:"account_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		e.stopAccount(p.AccountID)
		if err := e.store.DeleteAccount(ctx, p.AccountID); err != nil {
			return nil, true, err
		}
		_ = e.ui.Emit("accounts_changed", map[string]any{})
		e.ChatsChanged()
		return nil, true, nil
	}
	return nil, false, nil
}

func firstNonEmpty(a ...string) string {
	for _, s := range a {
		if s != "" {
			return s
		}
	}
	return ""
}

// finishGmailAuth waits for the browser sign-in, then creates (or re-authorizes) the account.
func (e *Engine) finishGmailAuth(app gmail.OAuthApp, done <-chan gmail.AuthOutcome, space string) {
	res, err := (<-done).Result()
	if err != nil {
		e.notice("Google sign-in didn't finish: " + err.Error())
		return
	}
	ctx := context.Background()
	id, err := e.store.UpsertAccount(ctx, "gmail", res.Email, res.Email)
	if err != nil {
		e.notice(err.Error())
		return
	}
	slog.Info("gmail account authorized", "account", id, "pubsub_scope", res.PubSub)
	_ = e.store.SetSecret(ctx, id, "refresh_token", res.RefreshToken)
	if space != "" {
		_ = e.store.SetAccountSpace(ctx, id, space)
	}
	_ = e.store.SetAccountEnabled(ctx, id, true)
	a, _ := e.store.Account(ctx, id)
	e.startAccount(context.Background(), a)
	_ = e.ui.Emit("accounts_changed", map[string]any{})
	e.notice(res.Email + " added. Importing the last 30 days…")
	if res.PubSub && app.ProjectID != "" {
		// The connector registers with the hub as it starts; give it a moment.
		for i := 0; i < 50 && e.Gmail.Connector(id) == nil; i++ {
			time.Sleep(100 * time.Millisecond)
		}
		if err := e.Gmail.SetupPubSub(ctx, e.Gmail.Connector(id), app.ProjectID); err != nil {
			slog.Warn("pubsub setup", "err", err)
			e.notice("Instant push isn't set up yet (" + err.Error() + "). Mail still syncs every 20 seconds.")
		} else {
			e.notice("Instant push is on: new mail arrives in ~1–3 seconds.")
		}
	}
}

// mailSend records an outgoing email (visible at once with the clock), then the outbox sends it
// after the undo window — or at the scheduled time for "Send later".
func (e *Engine) mailSend(ctx context.Context, params json.RawMessage) (any, error) {
	p, err := decode[struct {
		AccountID int64          `json:"account_id"`
		ChatID    int64          `json:"chat_id"`
		Mail      connector.Mail `json:"mail"`
		Files     []string       `json:"files"`
		SendAt    int64          `json:"send_at"` // ms; 0 = now (+ undo window)
	}](params)
	if err != nil {
		return nil, err
	}
	if len(p.Mail.To)+len(p.Mail.Cc)+len(p.Mail.Bcc) == 0 {
		return nil, errors.New("add at least one recipient")
	}
	if bad := mailfmt.BadAddress(append(append(append([]string{}, p.Mail.To...), p.Mail.Cc...), p.Mail.Bcc...)); bad != "" {
		return nil, fmt.Errorf("this address looks wrong: %s (it needs a name, an @ and a domain, like name@gmail.com)", bad)
	}
	acct, err := e.store.Account(ctx, p.AccountID)
	if err != nil {
		return nil, err
	}
	chatID := p.ChatID
	if chatID == 0 {
		b := make([]byte, 8)
		rand.Read(b)
		chatID, err = e.store.UpsertChat(ctx, acct.ID, store.ChatInfo{RemoteID: "new:" + hex.EncodeToString(b), Kind: "mail_thread", Title: p.Mail.Subject})
		if err != nil {
			return nil, err
		}
	}
	undo := 10 * time.Second
	if v, ok, _ := e.store.Setting(ctx, "mail.undo_seconds"); ok {
		if n, err := strconv.Atoi(v); err == nil {
			undo = time.Duration(n) * time.Second
		}
	}
	now := time.Now()
	at := now.Add(undo)
	if p.SendAt > 0 && time.UnixMilli(p.SendAt).After(at) {
		at = time.UnixMilli(p.SendAt)
	}
	if slot := e.limiter.Reserve(ctx, ratelimit.Request{AccountID: acct.ID, Network: acct.Network, ChatID: chatID, Actions: []ratelimit.Action{ratelimit.Message}}); slot.After(at) {
		at = slot
	}
	from := p.Mail.From
	if from == "" {
		from = acct.RemoteID
	}
	id, _, err := e.store.InsertMessage(ctx, store.Message{
		ChatID: chatID, IsFromMe: true, TS: now.UnixMilli(), Kind: "email", Body: p.Mail.Text,
		SenderID: from, Status: "queued",
	})
	if err != nil {
		return nil, err
	}
	_ = e.store.SetMessageStatus(ctx, id, "queued", "", "", at.UnixMilli())
	_ = e.store.PutMailMeta(ctx, id, store.MailMeta{Subject: p.Mail.Subject, From: from, To: p.Mail.To, Cc: p.Mail.Cc, Bcc: p.Mail.Bcc,
		Labels: []string{"SENT"}, Snippet: p.Mail.Text, HasBody: true})
	_ = e.store.PutMailBody(ctx, id, store.MailBody{Text: p.Mail.Text, HTML: p.Mail.HTML})
	payload, _ := json.Marshal(connector.Outgoing{Mail: &p.Mail, Files: p.Files, ChatID: chatID})
	if err := e.out.put(ctx, store.OutboxItem{MessageID: id, AccountID: acct.ID, NotBefore: at.UnixMilli(), Payload: string(payload)}); err != nil {
		return nil, err
	}
	e.ChatsChanged(chatID)
	return map[string]any{"message_id": id, "chat_id": chatID, "queued_until": at.UnixMilli()}, nil
}

func (e *Engine) mailBody(ctx context.Context, messageID int64) (store.MailBody, error) {
	if b, ok, err := e.store.MailBody(ctx, messageID); err == nil && ok {
		return b, nil
	}
	m, err := e.store.Message(ctx, messageID)
	if err != nil {
		return store.MailBody{}, err
	}
	chat, err := e.store.Chat(ctx, m.ChatID)
	if err != nil {
		return store.MailBody{}, err
	}
	bf, ok := e.connector(chat.AccountID).(connector.BodyFetcher)
	if !ok {
		return store.MailBody{Text: m.Body}, nil
	}
	b, err := bf.FetchBody(ctx, messageID)
	if err != nil {
		return store.MailBody{Text: m.Body}, err
	}
	if err := e.store.PutMailBody(ctx, messageID, b); err != nil {
		slog.Warn("store body", "err", err)
	}
	return b, nil
}

// syncFlagsToServer mirrors archive / mark-unread to mail servers (Gmail labels, IMAP flags & folders).
func (e *Engine) syncFlagsToServer(chatID int64, f store.ChatFlags) {
	if f.Archived == nil && f.MarkedUnread == nil {
		return
	}
	chat, err := e.store.Chat(context.Background(), chatID)
	if err != nil {
		return
	}
	// Chats whose "unread" also lives on the service (Fanvue): marking unread here marks it there,
	// so the website and phone agree. Marking read goes through MarkRead as always.
	if us, ok := e.connector(chat.AccountID).(interface {
		SetChatUnread(ctx context.Context, chatRemoteID string, unread bool) error
	}); ok && chat.Kind != "mail_thread" {
		if f.MarkedUnread != nil && *f.MarkedUnread {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
				defer cancel()
				if err := us.SetChatUnread(ctx, chat.RemoteID, true); err != nil {
					e.notice(err.Error())
				}
			}()
		}
		return
	}
	if chat.Kind != "mail_thread" || strings.HasPrefix(chat.RemoteID, "new:") {
		return
	}
	fs, ok := e.connector(chat.AccountID).(connector.FlagSyncer)
	if !ok {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if f.Archived != nil {
			if err := fs.SetArchived(ctx, chat.RemoteID, *f.Archived); err != nil {
				e.notice("Couldn't archive on the mail server: " + err.Error())
			}
		}
		if f.MarkedUnread != nil {
			_ = fs.SetUnread(ctx, chat.RemoteID, *f.MarkedUnread)
		}
	}()
}
