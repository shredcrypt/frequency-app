package engine

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/connectors/linkedin"
	"frequency/core/internal/connectors/messenger"
	"frequency/core/internal/connectors/telegram"
	"frequency/core/internal/connectors/whatsapp"
	"frequency/core/internal/gifs"
	"frequency/core/internal/mailfmt"
	"frequency/core/internal/store"
)

// Linker pairs a new account by QR code (WhatsApp, Signal). onQR may be called several times as codes rotate.
type Linker interface {
	Link(ctx context.Context, onQR func(code string)) (remoteID, displayName string, err error)
}

// Reactor sends emoji reactions.
type Reactor interface {
	React(ctx context.Context, chatRemoteID, msgRemoteID, senderID, emoji string) error
}

// Editor changes the text of one of your sent messages.
type Editor interface {
	Edit(ctx context.Context, chatRemoteID, msgRemoteID, text string) error
}

// Unsender deletes one of your sent messages for everyone.
type Unsender interface {
	Unsend(ctx context.Context, chatRemoteID, msgRemoteID string) error
}

type linking struct {
	mu        sync.Mutex
	cancels   map[string]context.CancelFunc
	passwords map[string]chan string
}

// AskPassword shows a password field in the app's link sheet and waits for it (Telegram 2-step).
func (e *Engine) AskPassword(network string) func(ctx context.Context) (string, error) {
	return func(ctx context.Context) (string, error) {
		ch := make(chan string, 1)
		e.link.mu.Lock()
		if e.link.passwords == nil {
			e.link.passwords = map[string]chan string{}
		}
		e.link.passwords[network] = ch
		e.link.mu.Unlock()
		_ = e.ui.Emit("link_password", map[string]any{"network": network})
		select {
		case pw := <-ch:
			return pw, nil
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
}

func (e *Engine) handleChatExtras(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "link.start":
		p, err := decode[struct {
			Network string `json:"network"`
			Space   string `json:"space"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		l := e.Linkers[p.Network]
		if l == nil {
			return nil, true, errors.New(p.Network + " can't be linked yet")
		}
		e.link.mu.Lock()
		if e.link.cancels == nil {
			e.link.cancels = map[string]context.CancelFunc{}
		}
		if c := e.link.cancels[p.Network]; c != nil {
			c()
		}
		lctx, cancel := context.WithCancel(context.Background())
		e.link.cancels[p.Network] = cancel
		e.link.mu.Unlock()
		go e.runLink(lctx, p.Network, p.Space, l)
		return nil, true, nil

	case "link.password":
		p, err := decode[struct {
			Network  string `json:"network"`
			Password string `json:"password"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		e.link.mu.Lock()
		ch := e.link.passwords[p.Network]
		e.link.mu.Unlock()
		if ch == nil {
			return nil, true, errors.New("no sign-in is waiting for a password")
		}
		ch <- p.Password
		return nil, true, nil

	case "cookie.login":
		// Cookies captured from a real sign-in page shown in a one-off window in the app.
		p, err := decode[struct {
			Network   string `json:"network"`
			Cookies   string `json:"cookies"`
			UserAgent string `json:"user_agent"`
			Space     string `json:"space"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		var remoteID, name, secret string
		switch p.Network {
		case "linkedin":
			remoteID, name, secret, err = linkedin.Login(ctx, p.Cookies, p.UserAgent)
		case "messenger":
			remoteID, name, secret, err = messenger.Login(ctx, p.Cookies)
		default:
			err = errors.New(p.Network + " sign-in isn't available yet")
		}
		if err != nil {
			return nil, true, err
		}
		id, err := e.store.UpsertAccount(ctx, p.Network, remoteID, name)
		if err != nil {
			return nil, true, err
		}
		_ = e.store.SetSecret(ctx, id, "session", secret)
		if p.Space != "" {
			_ = e.store.SetAccountSpace(ctx, id, p.Space)
		}
		_ = e.store.SetAccountEnabled(ctx, id, true)
		a, _ := e.store.Account(ctx, id)
		e.startAccount(context.Background(), a)
		_ = e.ui.Emit("accounts_changed", map[string]any{})
		return map[string]any{"account_id": id, "name": name}, true, nil

	case "gif.search":
		p, err := decode[struct {
			Query string `json:"query"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		key, _ := e.store.Secret(ctx, 0, "gif_key")
		res, err := gifs.Search(ctx, key, p.Query)
		return res, true, err

	case "gif.setKey":
		p, err := decode[struct {
			Key string `json:"key"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, e.store.SetSecret(ctx, 0, "gif_key", strings.TrimSpace(p.Key))

	case "gif.hasKey":
		key, _ := e.store.Secret(ctx, 0, "gif_key")
		return key != "", true, nil

	case "gif.download":
		// The picked GIF goes into the message box like any file, so a caption can be added before Enter.
		p, err := decode[struct {
			ChatID int64       `json:"chat_id"`
			GIF    gifs.Result `json:"gif"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		chat, err := e.store.Chat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		acct, _ := e.store.Account(ctx, chat.AccountID)
		mp4 := acct.Network == "whatsapp" || acct.Network == "signal" // they play GIFs as silent video
		path, err := gifs.Download(ctx, filepath.Join(e.dataDir, "gifs"), p.GIF, mp4)
		if err != nil {
			slog.Warn("gif download failed", "network", acct.Network, "id", p.GIF.ID, "err", err)
			return nil, true, err
		}
		slog.Info("gif downloaded", "network", acct.Network, "id", p.GIF.ID, "mp4", strings.HasSuffix(path, ".mp4"))
		return map[string]any{"path": path}, true, nil

	case "telegram.getApp":
		app, err := telegram.LoadApp(ctx, e.store)
		return map[string]any{"configured": err == nil, "api_id": app.ID}, true, nil

	case "telegram.setApp":
		p, err := decode[telegram.App](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, telegram.SaveApp(ctx, e.store, p)

	case "telegram.search":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Query     string `json:"query"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		tc, id, err := e.telegramConn(p.AccountID)
		if err != nil {
			return nil, true, err
		}
		found, err := tc.Search(ctx, p.Query)
		if err != nil {
			return nil, true, err
		}
		if found == nil {
			found = []telegram.Found{}
		}
		return map[string]any{"account_id": id, "results": found}, true, nil

	case "telegram.openChat":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Key       string `json:"key"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		tc, _, err := e.telegramConn(p.AccountID)
		if err != nil {
			return nil, true, err
		}
		chatID, err := tc.OpenChat(ctx, p.Key)
		if err != nil {
			slog.Warn("telegram open chat failed", "err", connector.Brief(err))
			return nil, true, err
		}
		return map[string]any{"chat_id": chatID}, true, nil

	case "whatsapp.openPhone":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Phone     string `json:"phone"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		wc, _, err := e.whatsappConn(p.AccountID)
		if err != nil {
			return nil, true, err
		}
		res, err := wc.OpenPhone(ctx, p.Phone)
		if err != nil {
			return nil, true, err
		}
		return res, true, nil

	case "link.cancel":
		p, _ := decode[struct {
			Network string `json:"network"`
		}](params)
		e.link.mu.Lock()
		if c := e.link.cancels[p.Network]; c != nil {
			c()
		}
		e.link.mu.Unlock()
		return nil, true, nil

	case "link.preview":
		p, err := decode[struct {
			URL string `json:"url"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		if v, _, _ := e.store.Setting(ctx, "privacy.link_previews"); v == "false" {
			return nil, true, errors.New("link previews are off")
		}
		pv, err := e.Previews.Get(ctx, p.URL)
		return pv, true, err

	case "chat.avatar":
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		var existing *string
		_ = e.store.DB.QueryRowContext(ctx, `SELECT avatar_path FROM chats WHERE id = ?`, p.ChatID).Scan(&existing)
		if existing != nil {
			return map[string]string{"path": *existing}, true, nil
		}
		chat, err := e.store.Chat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		af, ok := e.connector(chat.AccountID).(connector.AvatarFetcher)
		path := ""
		if ok {
			path, err = af.Avatar(ctx, chat.RemoteID, chat.Kind)
			if err != nil {
				return nil, true, err // transient: try again later
			}
		}
		_, _ = e.store.DB.ExecContext(ctx, `UPDATE chats SET avatar_path = ? WHERE id = ?`, path, p.ChatID)
		if path != "" {
			e.ChatsChanged(p.ChatID)
		}
		return map[string]string{"path": path}, true, nil

	case "attachment.open":
		p, err := decode[struct {
			AttachmentID int64 `json:"attachment_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		path, err := e.openAttachment(ctx, p.AttachmentID)
		return map[string]string{"path": path}, true, err

	case "message.react":
		p, err := decode[struct {
			MessageID int64  `json:"message_id"`
			Emoji     string `json:"emoji"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		m, err := e.store.Message(ctx, p.MessageID)
		if err != nil {
			return nil, true, err
		}
		chat, _ := e.store.Chat(ctx, m.ChatID)
		r, ok := e.connector(chat.AccountID).(Reactor)
		if !ok || m.RemoteID == "" {
			return nil, true, errors.New("reactions aren't supported here")
		}
		if err := r.React(ctx, chat.RemoteID, m.RemoteID, m.SenderID, p.Emoji); err != nil {
			slog.Warn("reaction failed", "network", chat.RemoteID[:min(4, len(chat.RemoteID))], "err", err)
			return nil, true, err
		}
		_, _ = e.store.ApplyReaction(ctx, chat.ID, m.RemoteID, store.Reaction{Key: p.Emoji, Sender: "me", FromMe: true}, p.Emoji == "")
		e.ChatsChanged(chat.ID)
		return nil, true, nil
	}
	if method == "message.edit" || method == "message.unsend" {
		p, err := decode[struct {
			MessageID int64  `json:"message_id"`
			Text      string `json:"text"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		m, err := e.store.Message(ctx, p.MessageID)
		if err != nil {
			return nil, true, err
		}
		if !m.IsFromMe || m.RemoteID == "" {
			return nil, true, errors.New("you can only change messages you've sent")
		}
		chat, _ := e.store.Chat(ctx, m.ChatID)
		if method == "message.edit" {
			ed, ok := e.connector(chat.AccountID).(Editor)
			text := strings.TrimSpace(p.Text)
			if !ok {
				return nil, true, errors.New("editing isn't supported here")
			}
			if text == "" {
				return nil, true, errors.New("the message can't be empty")
			}
			if err := ed.Edit(ctx, chat.RemoteID, m.RemoteID, text); err != nil {
				return nil, true, err
			}
			_, _ = e.store.DB.ExecContext(ctx, `UPDATE messages SET body = ?, edited_ts = ? WHERE id = ?`, text, time.Now().UnixMilli(), m.ID)
		} else {
			un, ok := e.connector(chat.AccountID).(Unsender)
			if !ok {
				return nil, true, errors.New("unsending isn't supported here")
			}
			if err := un.Unsend(ctx, chat.RemoteID, m.RemoteID); err != nil {
				return nil, true, err
			}
			_, _ = e.store.DB.ExecContext(ctx, `UPDATE messages SET deleted = 1, body = '' WHERE id = ?`, m.ID)
		}
		e.ChatsChanged(chat.ID)
		return nil, true, nil
	}
	return nil, false, nil
}

func (e *Engine) runLink(ctx context.Context, network, space string, l Linker) {
	remoteID, name, err := l.Link(ctx, func(code string) {
		_ = e.ui.Emit("link_qr", map[string]any{"network": network, "code": code})
	})
	if err != nil {
		if ctx.Err() == nil {
			_ = e.ui.Emit("link_error", map[string]any{"network": network, "error": err.Error()})
		}
		return
	}
	bg := context.Background()
	id, err := e.store.UpsertAccount(bg, network, remoteID, name)
	if err != nil {
		_ = e.ui.Emit("link_error", map[string]any{"network": network, "error": err.Error()})
		return
	}
	if space != "" {
		_ = e.store.SetAccountSpace(bg, id, space)
	}
	_ = e.store.SetAccountEnabled(bg, id, true)
	slog.Info("account linked", "network", network, "account", id)
	a, _ := e.store.Account(bg, id)
	e.startAccount(bg, a)
	_ = e.ui.Emit("accounts_changed", map[string]any{})
	_ = e.ui.Emit("link_done", map[string]any{"network": network, "account_id": id})
}

// openAttachment returns a local file for an attachment, downloading it on first open.
func (e *Engine) openAttachment(ctx context.Context, id int64) (string, error) {
	var msgID int64
	var name, ref, mt string
	var local *string
	err := e.store.DB.QueryRowContext(ctx, `SELECT message_id, name, remote_ref, local_path, mime FROM attachments WHERE id = ?`, id).
		Scan(&msgID, &name, &ref, &local, &mt)
	if errors.Is(err, sql.ErrNoRows) {
		return "", errors.New("this file isn't in Frequency's records any more")
	}
	if err != nil {
		return "", err
	}
	if local != nil && *local != "" {
		if _, err := os.Stat(*local); err != nil {
			if ref == "" {
				slog.Warn("attachment copy missing and can't be downloaded again", "attachment", id)
				return "", errors.New("the saved copy of this file is gone and this app can't download it again")
			}
			// The saved copy is gone (cache cleared, disk cleanup): download it again below.
			slog.Info("attachment copy missing, downloading again", "attachment", id)
			local = nil
		}
	}
	if local != nil && *local != "" {
		// Files saved earlier with an odd extension (photo.pjpeg, video.mpg4): rename so macOS opens them.
		if fixed := filepath.Join(filepath.Dir(*local), mailfmt.FixName(filepath.Base(*local), mt)); fixed != *local {
			if os.Rename(*local, fixed) == nil {
				_, _ = e.store.DB.ExecContext(ctx, `UPDATE attachments SET local_path = ?, name = ? WHERE id = ?`, fixed, filepath.Base(fixed), id)
				return fixed, nil
			}
		}
		return *local, nil
	}
	name = mailfmt.FixName(name, mt)
	m, err := e.store.Message(ctx, msgID)
	if err != nil {
		return "", err
	}
	chat, _ := e.store.Chat(ctx, m.ChatID)
	af, ok := e.connector(chat.AccountID).(connector.AttachmentFetcher)
	if !ok {
		return "", errors.New("this attachment can't be downloaded")
	}
	path, err := af.FetchAttachment(ctx, msgID, ref, name)
	if err != nil {
		slog.Warn("attachment download failed", "account", chat.AccountID, "attachment", id, "err", err)
		return "", err
	}
	_, _ = e.store.DB.ExecContext(ctx, `UPDATE attachments SET local_path = ? WHERE id = ?`, path, id)
	return path, nil
}

// telegramConn returns the running Telegram account (the given one, or the first when 0).
func (e *Engine) telegramConn(accountID int64) (*telegram.Connector, int64, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if accountID != 0 {
		if tc, ok := e.conns[accountID].(*telegram.Connector); ok {
			return tc, accountID, nil
		}
		return nil, 0, errors.New("That Telegram account isn't connected. Link it in Settings → Accounts.")
	}
	var best int64
	var conn *telegram.Connector
	for id, c := range e.conns {
		if tc, ok := c.(*telegram.Connector); ok && (conn == nil || id < best) {
			best, conn = id, tc
		}
	}
	if conn == nil {
		return nil, 0, errors.New("Telegram isn't connected. Link it in Settings → Accounts.")
	}
	return conn, best, nil
}

// whatsappConn returns the running WhatsApp account (the given one, or the first when 0).
func (e *Engine) whatsappConn(accountID int64) (*whatsapp.Connector, int64, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if accountID != 0 {
		if wc, ok := e.conns[accountID].(*whatsapp.Connector); ok {
			return wc, accountID, nil
		}
		return nil, 0, errors.New("That WhatsApp account isn't connected. Link it in Settings → Accounts.")
	}
	var best int64
	var conn *whatsapp.Connector
	for id, c := range e.conns {
		if wc, ok := c.(*whatsapp.Connector); ok && (conn == nil || id < best) {
			best, conn = id, wc
		}
	}
	if conn == nil {
		return nil, 0, errors.New("WhatsApp isn't connected. Link it in Settings → Accounts.")
	}
	return conn, best, nil
}
