package engine

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"frequency/core/internal/ai"
)

// Photos in AI chats: before a draft is written, the newest photos they sent are looked at by a
// vision model once, and the one-line description is kept (ai_media_notes) so the draft can react
// to what is in them. A photo that couldn't be described shows as a plain [photo] and is tried
// again after aiPhotoRetryAfter.

const (
	aiPhotosPerDraft  = 3
	aiPhotoLookback   = 8 // newest messages searched for photos
	aiPhotoMaxBytes   = 40 << 20
	aiPhotoRetryAfter = 10 * time.Minute
	// A photo the models refused is not sent again for a day (each try costs free requests).
	aiPhotoDeclinedWait = 24 * time.Hour
)

// describeImage is the vision call; tests swap it so they never touch the network.
var describeImage = ai.DescribeImage

var aiPhotoFailed sync.Map // attachment id → time it may be tried again

func (e *Engine) aiPhotosInit(ctx context.Context) {
	if _, err := e.store.DB.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS ai_media_notes (
		attachment_id INTEGER PRIMARY KEY, message_id INTEGER NOT NULL, note TEXT NOT NULL,
		model TEXT NOT NULL DEFAULT '', ms INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL)`); err != nil {
		slog.Warn("ai media notes table", "err", err)
	}
}

// aiPhotoLabel is how a message with a file reads in the draft prompt.
func aiPhotoLabel(kind, note string) string {
	switch kind {
	case "image":
		if note != "" {
			return "[photo: " + note + "]"
		}
		return "[photo]"
	case "audio":
		return "[voice note]"
	case "gif":
		return "[GIF]"
	case "sticker":
		if note != "" {
			return "[sticker: " + note + "]"
		}
		return "[sticker]"
	case "video":
		return "[video]"
	case "file":
		return "[file]"
	}
	return "[" + kind + "]"
}

type aiPhotoRef struct {
	messageID, attachmentID int64
	mime                    string
}

// aiPhotoResult is what looking at a draft's photos gave: descriptions by message id, the model
// requests it took, and, when a photo couldn't be described, why in plain words.
type aiPhotoResult struct {
	notes    map[int64]string
	requests int
	problem  string
}

// aiPhotoNotes describes the photos among messageIDs (their messages, newest first). Cached ones
// come back at once; new ones are looked at side by side, capped by ctx.
func (e *Engine) aiPhotoNotes(ctx context.Context, key string, messageIDs []int64) aiPhotoResult {
	res := aiPhotoResult{notes: map[int64]string{}}
	out := res.notes
	if len(messageIDs) == 0 {
		return res
	}
	var todo []aiPhotoRef
	for _, mid := range messageIDs {
		var ref aiPhotoRef
		var size int64
		err := e.store.DB.QueryRowContext(ctx, `SELECT id, mime, size FROM attachments WHERE message_id = ? ORDER BY id LIMIT 1`, mid).
			Scan(&ref.attachmentID, &ref.mime, &size)
		if err != nil || !strings.HasPrefix(ref.mime, "image/") || ref.mime == "image/gif" || size > aiPhotoMaxBytes {
			continue
		}
		ref.messageID = mid
		var note string
		if e.store.DB.QueryRowContext(ctx, `SELECT note FROM ai_media_notes WHERE attachment_id = ?`, ref.attachmentID).Scan(&note) == nil && note != "" {
			out[mid] = note
			continue
		}
		if t, ok := aiPhotoFailed.Load(ref.attachmentID); ok && time.Now().Before(t.(time.Time)) {
			if res.problem == "" {
				res.problem = "it couldn't be described earlier, and it will be tried again later"
			}
			continue
		}
		todo = append(todo, ref)
		if len(todo)+len(out) >= aiPhotosPerDraft {
			break
		}
	}
	if len(todo) == 0 {
		return res
	}
	var mu sync.Mutex
	var wg sync.WaitGroup
	for _, ref := range todo {
		wg.Add(1)
		go func(ref aiPhotoRef) {
			defer wg.Done()
			t0 := time.Now()
			note, model, calls, err := e.aiDescribePhoto(ctx, key, ref)
			ms := time.Since(t0).Milliseconds()
			mu.Lock()
			res.requests += calls
			mu.Unlock()
			if err != nil {
				wait := aiPhotoRetryAfter
				if errors.Is(err, ai.ErrDeclined) {
					wait = aiPhotoDeclinedWait
				}
				aiPhotoFailed.Store(ref.attachmentID, time.Now().Add(wait))
				slog.Warn("ai photo not described", "message", ref.messageID, "attachment", ref.attachmentID, "ms", ms, "requests", calls, "err", err)
				mu.Lock()
				if res.problem == "" {
					res.problem = photoProblem(err)
				}
				mu.Unlock()
				return
			}
			aiPhotoFailed.Delete(ref.attachmentID)
			if _, err := e.store.DB.ExecContext(context.WithoutCancel(ctx), `INSERT OR REPLACE INTO ai_media_notes
				(attachment_id, message_id, note, model, ms, created_at) VALUES (?, ?, ?, ?, ?, ?)`,
				ref.attachmentID, ref.messageID, note, model, ms, time.Now().UnixMilli()); err != nil {
				slog.Warn("ai photo note save", "err", err)
			}
			slog.Info("ai photo described", "message", ref.messageID, "model", model, "ms", ms, "words", len(strings.Fields(note)))
			mu.Lock()
			out[ref.messageID] = note
			mu.Unlock()
		}(ref)
	}
	wg.Wait()
	return res
}

// photoProblem says in plain words why a photo wasn't looked at.
func photoProblem(err error) string {
	switch {
	case errors.Is(err, ai.ErrDeclined):
		return "the free AI models refused to describe it"
	case errors.Is(err, ai.ErrDailyLimit):
		// Drafts may keep coming from the backups, which read text only: say when photos work again.
		return "photos can be looked at again " + ai.OpenRouterBackWords(time.Now()) + " (OpenRouter's free requests are used up, and the backups read text only)"
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		return "it took too long to look at"
	case strings.HasPrefix(err.Error(), "download:"):
		return "it couldn't be downloaded"
	case strings.HasPrefix(err.Error(), "resize:"):
		return "this Mac couldn't open the photo file"
	}
	return "the free AI models couldn't look at it right now" // details are in core.log
}

// aiDescribePhoto downloads the photo if needed, makes a small JPEG copy (sips, part of macOS:
// handles HEIC, PNG, WebP; longest side 1024 px) and asks the vision model about it.
func (e *Engine) aiDescribePhoto(ctx context.Context, key string, ref aiPhotoRef) (string, string, int, error) {
	path, err := e.openAttachment(ctx, ref.attachmentID)
	if err != nil {
		return "", "", 0, fmt.Errorf("download: %w", err)
	}
	dir, err := os.MkdirTemp(e.dataDir, "aiphoto-")
	if err != nil {
		return "", "", 0, err
	}
	defer os.RemoveAll(dir)
	small := filepath.Join(dir, "p.jpg")
	cctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if out, err := exec.CommandContext(cctx, "/usr/bin/sips", "-s", "format", "jpeg", "-s", "formatOptions", "75", "-Z", "1024", path, "--out", small).CombinedOutput(); err != nil {
		return "", "", 0, fmt.Errorf("resize: %v %s", err, strings.TrimSpace(string(out)))
	}
	img, err := os.ReadFile(small)
	if err != nil {
		return "", "", 0, err
	}
	return describeImage(ctx, key, img, "image/jpeg")
}
