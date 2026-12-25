package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"log/slog"
	"path/filepath"
	"slices"
	"time"

	"frequency/core/internal/connectors/fanvue"
)

// Your own Fanvue app's settings (docs/fanvue-setup.md): OAUTH_CLIENT_ID, OAUTH_CLIENT_SECRET and,
// for captions, MISTRAL_API_KEY. Kept in the encrypted library once a sign-in with them has worked.
func (e *Engine) fanvueEnv() string { return filepath.Join(e.dataDir, "fanvue.env") }

// fanvueApp is the Fanvue app to sign in with. fanvue.env wins while it is there, so a wrong ID or a
// new secret is put right by correcting the file and signing in again.
func (e *Engine) fanvueApp(ctx context.Context) (fanvue.App, error) {
	saved, savedErr := fanvue.LoadApp(ctx, e.store)
	app, err := fanvue.ImportEnv(e.fanvueEnv())
	switch {
	case err == nil:
		if app.MistralKey == "" {
			app.MistralKey = saved.MistralKey
		}
		return app, nil
	case !errors.Is(err, fs.ErrNotExist):
		return app, errors.New("Frequency can't use the file fanvue.env in its data folder: " + err.Error() + ". Correct it (the steps are in docs/fanvue-setup.md in the Frequency folder) and sign in again.")
	case savedErr != nil:
		return app, errors.New("Fanvue needs your own Fanvue app first. The steps are in docs/fanvue-setup.md in the Frequency folder.")
	}
	return saved, nil
}

func (e *Engine) handleFanvue(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "fanvue.status":
		app, err := e.fanvueApp(ctx)
		prompt, _, _ := e.store.Setting(ctx, "fanvue.caption_prompt")
		if prompt == "" {
			prompt = fanvue.DefaultCaptionPrompt
		}
		saved, _ := fanvue.LoadApp(ctx, e.store) // captions use the saved key
		return map[string]any{"has_app": err == nil, "has_mistral": saved.MistralKey != "",
			"redirect": app.Redirect, "caption_prompt": prompt}, true, nil

	case "fanvue.setMistralKey":
		p, err := decode[struct {
			Key string `json:"key"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		app, err := fanvue.LoadApp(ctx, e.store)
		if err != nil {
			return nil, true, errors.New("Sign in to Fanvue first, then save the Mistral key.")
		}
		app.MistralKey = p.Key
		return nil, true, fanvue.SaveApp(ctx, e.store, app)

	case "fanvue.setCaptionPrompt":
		p, err := decode[struct {
			Prompt string `json:"prompt"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		return nil, true, e.store.SetSetting(ctx, "fanvue.caption_prompt", p.Prompt)

	case "fanvue.login":
		p, err := decode[struct {
			Space string `json:"space"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		app, err := e.fanvueApp(ctx)
		if err != nil {
			slog.Warn("fanvue sign-in: no usable app", "err", err)
			return nil, true, err
		}
		turn := e.fanvueLogins.Add(1)
		url, done, err := fanvue.BeginAuth(context.Background(), app)
		if err != nil {
			slog.Warn("fanvue sign-in: couldn't start", "err", err)
			return nil, true, err
		}
		go e.finishFanvueLogin(app, done, p.Space, turn)
		return map[string]string{"url": url}, true, nil

	case "fanvue.vault":
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Cursor string `json:"cursor"`
			Type   string `json:"type"`
			Name   string `json:"name"`
			Folder string `json:"folder"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, _, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		items, next, err := fc.Vault(ctx, p.Cursor, p.Type, p.Name, p.Folder)
		if err != nil {
			slog.Warn("fanvue vault", "err", err)
		}
		return map[string]any{"items": items, "next": next}, true, err

	case "fanvue.folders":
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, _, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		names, err := fc.Folders(ctx)
		return map[string]any{"folders": names}, true, err

	case "fanvue.chatMedia":
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Cursor string `json:"cursor"`
			Limit  int    `json:"limit"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		items, next, err := fc.ChatMedia(ctx, fan, p.Cursor, p.Limit)
		if err != nil {
			slog.Warn("fanvue chat media", "err", err)
		} else {
			slog.Info("fanvue chat media", "items", len(items))
		}
		return map[string]any{"items": items, "next": next}, true, err

	case "fanvue.fanStats":
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		st, err := fc.FanStats(ctx, fan)
		if err != nil {
			slog.Warn("fanvue fan stats", "err", err)
		}
		return st, true, err

	case "fanvue.fanInfo":
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		info, err := fc.Info(ctx, fan)
		return info, true, err

	case "fanvue.setNotes":
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Notes  string `json:"notes"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		saved, err := fc.SetNotes(ctx, fan, p.Notes)
		return map[string]string{"notes": saved}, true, err

	case "fanvue.setNickname":
		p, err := decode[struct {
			ChatID   int64  `json:"chat_id"`
			Nickname string `json:"nickname"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		return nil, true, fc.SetNickname(ctx, fan, p.Nickname)

	case "fanvue.setMuted":
		p, err := decode[struct {
			ChatID int64 `json:"chat_id"`
			Muted  bool  `json:"muted"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		return nil, true, fc.SetMuted(ctx, fan, p.Muted)

	case "fanvue.templates":
		p, err := decode[struct {
			ChatID int64  `json:"chat_id"`
			Cursor string `json:"cursor"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, _, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		items, next, err := fc.Templates(ctx, p.Cursor)
		if items == nil {
			items = []fanvue.Template{}
		}
		return map[string]any{"items": items, "next": next}, true, err

	case "fanvue.sendMedia":
		p, err := decode[struct {
			ChatID     int64    `json:"chat_id"`
			Text       string   `json:"text"`
			Media      []string `json:"media"`
			PriceCents int      `json:"price_cents"`
			Preview    string   `json:"preview"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		if len(p.Media) == 0 {
			return nil, true, errors.New("pick something from your vault first")
		}
		fc, fan, err := e.fanvueChat(ctx, p.ChatID)
		if err != nil {
			return nil, true, err
		}
		id, err := fc.SendMedia(ctx, fan, p.Text, p.Media, p.PriceCents, p.Preview)
		return map[string]string{"message_uuid": id}, true, err

	case "fanvue.backupLogin":
		// A second, separate Fanvue sign-in for the iPhone app's own use while the Mac sleeps. It is
		// never saved here: the result goes to the app (then, encrypted, to the phone). Two separate
		// sign-ins have separate tokens, so the Mac and the phone never refresh (and revoke) each other's.
		app, err := fanvue.LoadApp(ctx, e.store)
		if err != nil {
			return nil, true, errors.New("sign in to Fanvue on this Mac first")
		}
		turn := e.fanvueBackups.Add(1)
		url, done, err := fanvue.BeginAuth(context.Background(), app)
		if err != nil {
			slog.Warn("fanvue backup sign-in: couldn't start", "err", err)
			return nil, true, err
		}
		go func() {
			o := <-done
			if errors.Is(o.Err, fanvue.ErrReplaced) && e.fanvueBackups.Load() != turn {
				return // the phone asked again: that newer sign-in answers it
			}
			if o.Err != nil {
				slog.Warn("fanvue backup sign-in failed", "err", o.Err)
				_ = e.ui.Emit("fanvue_backup", map[string]any{"ok": false, "error": o.Err.Error()})
				return
			}
			name := o.Me.DisplayName
			if name == "" {
				name = "@" + o.Me.Handle
			}
			_ = e.ui.Emit("fanvue_backup", map[string]any{"ok": true, "session": o.Session, "name": name,
				"me": o.Me.UUID, "client_id": app.ClientID, "client_secret": app.ClientSecret})
		}()
		return map[string]string{"url": url}, true, nil

	case "fanvue.caption":
		p, err := decode[struct {
			Path string `json:"path"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		app, err := fanvue.LoadApp(ctx, e.store)
		if err != nil {
			return nil, true, err
		}
		prompt, _, _ := e.store.Setting(ctx, "fanvue.caption_prompt")
		text, err := fanvue.Caption(ctx, app.MistralKey, prompt, p.Path)
		return text, true, err

	case "fanvue.schedule":
		p, err := decode[struct {
			AccountID int64  `json:"account_id"`
			Audience  string `json:"audience"`
			Items     []struct {
				Path      string `json:"path"`
				Caption   string `json:"caption"`
				PublishAt int64  `json:"publish_at"` // unix ms
			} `json:"items"`
		}](params)
		if err != nil {
			return nil, true, err
		}
		fc, ok := e.connector(p.AccountID).(*fanvue.Connector)
		if !ok {
			return nil, true, errors.New("that Fanvue account isn't connected")
		}
		cl, ok := fc.Client()
		if !ok {
			return nil, true, errors.New("sign in to Fanvue first")
		}
		if p.Audience == "" {
			p.Audience = "subscribers"
		}
		// Runs in the background; progress arrives as fanvue_schedule events.
		go func() {
			ctx := context.Background()
			total := len(p.Items)
			for i, it := range p.Items {
				emit := func(phase, errText string) {
					_ = e.ui.Emit("fanvue_schedule", map[string]any{"index": i, "total": total, "phase": phase, "error": errText})
				}
				emit("uploading", "")
				id, err := fanvue.UploadMedia(ctx, cl, it.Path)
				if err == nil {
					emit("processing", "")
					err = fanvue.WaitReady(ctx, cl, id)
				}
				if err == nil {
					emit("scheduling", "")
					_, err = fanvue.CreatePost(ctx, cl, p.Audience, []string{id}, time.UnixMilli(it.PublishAt), it.Caption)
				}
				if err != nil {
					emit("failed", err.Error())
					continue
				}
				emit("done", "")
			}
			_ = e.ui.Emit("fanvue_schedule", map[string]any{"finished": true, "total": total})
		}()
		return map[string]any{"started": len(p.Items)}, true, nil
	}
	return nil, false, nil
}

func (e *Engine) finishFanvueLogin(app fanvue.App, done <-chan fanvue.AuthOutcome, space string, turn int64) {
	o := <-done
	ctx := context.Background()
	if errors.Is(o.Err, fanvue.ErrReplaced) && e.fanvueLogins.Load() != turn { // the newer sign-in reports how it went
		return
	}
	if o.Err == nil { // Fanvue accepted this ID and secret: only now keep them
		o.Err = fanvue.SaveApp(ctx, e.store, app)
	}
	if o.Err != nil {
		slog.Warn("fanvue sign-in failed", "err", o.Err)
		_ = e.ui.Emit("fanvue_login", map[string]any{"ok": false, "error": o.Err.Error()})
		return
	}
	name := o.Me.DisplayName
	if name == "" {
		name = "@" + o.Me.Handle
	}
	id, err := e.store.UpsertAccount(ctx, "fanvue", o.Me.UUID, name)
	if err != nil {
		_ = e.ui.Emit("fanvue_login", map[string]any{"ok": false, "error": err.Error()})
		return
	}
	_ = e.store.SetSecret(ctx, id, "session", o.Session)
	if space != "" {
		_ = e.store.SetAccountSpace(ctx, id, space)
	}
	_ = e.store.SetAccountEnabled(ctx, id, true)
	// AI reply drafts for Fanvue, like Signal (you can switch them off in Settings → AI).
	cfg := e.aiConfig(ctx)
	if !slices.Contains(cfg.Networks, "fanvue") {
		cfg.Networks = append(cfg.Networks, "fanvue")
		if b, err := json.Marshal(cfg); err == nil {
			_ = e.store.SetSetting(ctx, "ai.config", string(b))
			e.aiInvalidate()
		}
	}
	if old := e.connector(id); old != nil {
		old.Stop()
	}
	a, _ := e.store.Account(ctx, id)
	e.startAccount(context.Background(), a)
	_ = e.ui.Emit("accounts_changed", map[string]any{})
	_ = e.ui.Emit("fanvue_login", map[string]any{"ok": true, "name": name})
}

// fanvueChat finds the Fanvue connection and the fan for one of your Fanvue chats.
func (e *Engine) fanvueChat(ctx context.Context, chatID int64) (*fanvue.Connector, string, error) {
	c, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return nil, "", err
	}
	fc, ok := e.connector(c.AccountID).(*fanvue.Connector)
	if !ok {
		return nil, "", errors.New("Fanvue isn't connected — sign in again")
	}
	if _, ok := fc.Client(); !ok {
		return nil, "", errors.New("Fanvue isn't signed in — sign in again")
	}
	return fc, c.RemoteID, nil
}
