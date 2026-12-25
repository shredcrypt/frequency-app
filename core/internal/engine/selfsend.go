package engine

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"

	"frequency/core/internal/connector"
)

// Checking that sending really works needs a real send. These calls can only ever reach a chat with
// nobody in it but you (Signal's Note to Self, or a WhatsApp group whose only member is you). The
// network is asked who is in the chat each time, right before anything is sent or removed.

// onlyMe is implemented by networks that can say whether a chat holds nobody but the account's owner.
type onlyMe interface {
	OnlyMe(ctx context.Context, chatRemoteID string) (bool, error)
}

var errNotOnlyMe = errors.New("That chat isn't only you, so nothing was done.")

func (e *Engine) mustBeOnlyMe(ctx context.Context, chatID int64) error {
	chat, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return err
	}
	c, ok := e.connector(chat.AccountID).(onlyMe)
	if !ok {
		return errNotOnlyMe
	}
	mine, err := c.OnlyMe(ctx, chat.RemoteID)
	if err != nil {
		return fmt.Errorf("couldn't check who is in that chat, so nothing was done: %w", err)
	}
	if !mine {
		return errNotOnlyMe
	}
	return nil
}

func (e *Engine) handleSelf(ctx context.Context, method string, params json.RawMessage) (any, bool, error) {
	switch method {
	case "self.chat": // find the chat with only you in it
		p, err := decode[struct {
			Network string `json:"network"`
			Title   string `json:"title"` // WhatsApp: the group's name, or part of it
		}](params)
		if err != nil {
			return nil, true, err
		}
		q, args := `SELECT c.id FROM chats c JOIN accounts a ON a.id = c.account_id WHERE a.network = 'signal' AND a.enabled = 1 AND c.remote_id = a.remote_id`, []any{}
		if p.Network == "whatsapp" {
			q = `SELECT c.id FROM chats c JOIN accounts a ON a.id = c.account_id WHERE a.network = 'whatsapp' AND a.enabled = 1 AND c.kind = 'group' AND instr(lower(c.title), lower(?)) > 0 ORDER BY c.last_ts DESC LIMIT 10`
			args = []any{p.Title}
			if len(strings.TrimSpace(p.Title)) < 3 {
				return nil, true, errNotOnlyMe
			}
		} else if p.Network != "signal" {
			return nil, true, errNotOnlyMe
		}
		rows, err := e.store.DB.QueryContext(ctx, q, args...)
		if err != nil {
			return nil, true, err
		}
		var ids []int64
		for rows.Next() {
			var id int64
			if rows.Scan(&id) == nil {
				ids = append(ids, id)
			}
		}
		rows.Close()
		var mine []int64
		last := errNotOnlyMe
		for _, id := range ids {
			if err := e.mustBeOnlyMe(ctx, id); err != nil {
				last = err
				continue
			}
			mine = append(mine, id)
		}
		if len(mine) == 0 {
			return nil, true, fmt.Errorf("%w (looked at %d chats)", last, len(ids))
		}
		var names []string
		for _, id := range mine {
			chat, err := e.store.Chat(ctx, id)
			if err != nil {
				return nil, true, err
			}
			if len(mine) == 1 || strings.EqualFold(strings.TrimSpace(chat.Title), strings.TrimSpace(p.Title)) {
				return map[string]any{"chat_id": id, "title": chat.Title}, true, nil
			}
			names = append(names, chat.Title)
		}
		return nil, true, fmt.Errorf("several chats like that hold only you, so nothing was done. Say which: %q", names)

	case "self.report", "self.stop", "self.unsend":
		p, err := decode[struct {
			MessageID int64 `json:"message_id"`
			Fetch     bool  `json:"fetch"` // download the file back from the network and compare it
		}](params)
		if err != nil {
			return nil, true, err
		}
		m, err := e.store.Message(ctx, p.MessageID)
		if err != nil {
			return nil, true, errors.New("no such message")
		}
		if err := e.mustBeOnlyMe(ctx, m.ChatID); err != nil {
			return nil, true, err
		}
		raw, _ := json.Marshal(map[string]any{"message_id": p.MessageID})
		switch method {
		case "self.stop":
			res, err := e.Handle("message.cancel", raw)
			return res, true, err
		case "self.unsend":
			res, err := e.Handle("message.unsend", raw)
			return res, true, err
		}
		var reason string
		_ = e.store.DB.QueryRowContext(ctx, `SELECT error FROM messages WHERE id = ?`, m.ID).Scan(&reason)
		out := map[string]any{"status": m.Status, "kind": m.Kind, "text": m.Body, "reason": reason, "on_network": m.RemoteID != ""}
		var id, size int64
		var name, mime, local, ref, thumb string
		var w, h, ms int64
		if e.store.DB.QueryRowContext(ctx, `SELECT id, name, mime, size, width, height, duration_ms, COALESCE(local_path, ''), remote_ref, COALESCE(thumb_path, '')
			FROM attachments WHERE message_id = ? ORDER BY id LIMIT 1`, m.ID).Scan(&id, &name, &mime, &size, &w, &h, &ms, &local, &ref, &thumb) == nil {
			out["file"] = map[string]any{"name": name, "mime": mime, "bytes": size, "width": w, "height": h, "duration_ms": ms, "has_preview": thumb != ""}
			if p.Fetch {
				same, err := e.fetchAndCompare(ctx, m.ChatID, ref, local)
				out["arrived_identical"] = same
				if err != nil {
					out["fetch_error"] = connector.Brief(err)
				}
			}
		}
		return out, true, nil
	}
	return nil, false, nil
}

// fetchAndCompare downloads a sent file from the network, as the other side would, and compares it
// byte for byte with what was meant to be sent.
func (e *Engine) fetchAndCompare(ctx context.Context, chatID int64, ref, local string) (bool, error) {
	chat, err := e.store.Chat(ctx, chatID)
	if err != nil {
		return false, err
	}
	af, ok := e.connector(chat.AccountID).(connector.AttachmentFetcher)
	if !ok || ref == "" {
		return false, errors.New("nothing to download it with")
	}
	const scratch = 0 // attachments/0 never belongs to a message
	path, err := af.FetchAttachment(ctx, scratch, ref, "check")
	if err != nil {
		return false, err
	}
	defer os.RemoveAll(filepath.Join(e.dataDir, "attachments", fmt.Sprint(scratch)))
	a, err := fileHash(path)
	if err != nil {
		return false, err
	}
	b, err := fileHash(local)
	if err != nil {
		return false, err
	}
	slog.Info("self check: compared a sent file with what arrived", "same", a == b)
	return a == b, nil
}

func fileHash(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
