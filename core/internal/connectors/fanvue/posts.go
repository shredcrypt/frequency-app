package fanvue

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const chunkBytes = 10 << 20 // Fanvue's recommended multipart size

// MediaType from a file name.
func MediaType(path string) string {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".mp4", ".mov", ".m4v", ".webm":
		return "video"
	case ".mp3", ".m4a", ".wav", ".ogg", ".aac":
		return "audio"
	default:
		return "image"
	}
}

// UploadMedia uploads a file in 10 MB parts, reading one part at a time (never the whole file into memory).
func UploadMedia(ctx context.Context, c *client, path string, progress ...func(sent, total int64)) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return "", err
	}
	name := filepath.Base(path)
	var init struct {
		MediaUUID string `json:"mediaUuid"`
		UploadID  string `json:"uploadId"`
	}
	if err := c.do(ctx, "POST", "/media/uploads", map[string]any{"name": name, "filename": name, "mediaType": MediaType(path)}, &init); err != nil {
		return "", err
	}
	type part struct {
		ETag       string `json:"ETag"`
		PartNumber int    `json:"PartNumber"`
	}
	var parts []part
	buf := make([]byte, chunkBytes)
	total := info.Size()
	for n, off := 1, int64(0); off < total || n == 1; n++ {
		size := int64(chunkBytes)
		if total-off < size {
			size = total - off
		}
		if _, err := f.ReadAt(buf[:size], off); err != nil && err != io.EOF {
			return "", err
		}
		var signed string
		if err := c.do(ctx, "GET", fmt.Sprintf("/media/uploads/%s/parts/%d/url", init.UploadID, n), nil, &signed); err != nil {
			return "", err
		}
		signed = strings.Trim(signed, `"`)
		req, _ := http.NewRequestWithContext(ctx, "PUT", signed, bytes.NewReader(buf[:size]))
		req.Header.Set("Content-Type", "application/octet-stream")
		resp, err := uploadClient.Do(req)
		if err != nil {
			return "", err
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if resp.StatusCode/100 != 2 {
			return "", fmt.Errorf("upload part %d failed: %s", n, resp.Status)
		}
		etag := strings.Trim(resp.Header.Get("ETag"), `"`)
		if etag == "" {
			return "", errors.New("upload part missing ETag")
		}
		parts = append(parts, part{etag, n})
		off += size
		for _, p := range progress {
			p(off, total)
		}
		if off >= total {
			break
		}
	}
	if err := c.do(ctx, "PATCH", "/media/uploads/"+init.UploadID, map[string]any{"parts": parts}, nil); err != nil {
		return "", err
	}
	return init.MediaUUID, nil
}

// WaitReady waits (up to 4 min) for Fanvue to finish processing an upload.
func WaitReady(ctx context.Context, c *client, mediaUUID string) error {
	deadline := time.Now().Add(4 * time.Minute)
	for time.Now().Before(deadline) {
		var s struct {
			Status string `json:"status"`
		}
		if err := c.do(ctx, "GET", "/media/"+mediaUUID, nil, &s); err != nil {
			return err
		}
		switch s.Status {
		case "ready":
			return nil
		case "error":
			return errors.New("Fanvue couldn't process that file")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
	return errors.New("timed out waiting for Fanvue to process the upload")
}

// CreatePost schedules a post; publishAt is ISO 8601. Fanvue publishes it itself.
func CreatePost(ctx context.Context, c *client, audience string, media []string, publishAt time.Time, text string) (string, error) {
	body := map[string]any{"audience": audience, "mediaUuids": media, "publishAt": publishAt.UTC().Format(time.RFC3339)}
	if t := strings.TrimSpace(text); t != "" {
		body["text"] = t
	}
	var res struct {
		UUID string `json:"uuid"`
	}
	err := c.do(ctx, "POST", "/posts", body, &res)
	return res.UUID, err
}

// Caption asks Mistral's vision model (Pixtral) for a caption, exactly like the old app.
// The app hands over a downscaled JPEG so the request stays small.
func Caption(ctx context.Context, apiKey, prompt, imagePath string) (string, error) {
	if strings.TrimSpace(apiKey) == "" {
		return "", errors.New("no Mistral key saved (Settings → Fanvue)")
	}
	img, err := os.ReadFile(imagePath)
	if err != nil {
		return "", err
	}
	if prompt == "" {
		prompt = DefaultCaptionPrompt
	}
	payload := map[string]any{
		"model": "pixtral-12b-latest", "temperature": 0.7, "max_tokens": 220,
		"messages": []any{map[string]any{"role": "user", "content": []any{
			map[string]any{"type": "text", "text": prompt},
			map[string]any{"type": "image_url", "image_url": "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(img)},
		}}},
	}
	b, _ := json.Marshal(payload)
	req, _ := http.NewRequestWithContext(ctx, "POST", "https://api.mistral.ai/v1/chat/completions", bytes.NewReader(b))
	req.Header.Set("Authorization", "Bearer "+apiKey)
	req.Header.Set("Content-Type", "application/json")
	resp, err := httpc.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	var out struct {
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
		} `json:"choices"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
		Message string `json:"message"`
	}
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	_ = json.Unmarshal(data, &out)
	if resp.StatusCode/100 != 2 {
		msg := out.Message
		if out.Error != nil {
			msg = out.Error.Message
		}
		if msg == "" {
			msg = strings.TrimSpace(string(data))
		}
		return "", fmt.Errorf("Mistral %d: %s", resp.StatusCode, msg)
	}
	if len(out.Choices) == 0 {
		return "", errors.New("Mistral returned no caption")
	}
	var text string
	raw := out.Choices[0].Message.Content
	if json.Unmarshal(raw, &text) != nil {
		var parts []struct {
			Text string `json:"text"`
		}
		_ = json.Unmarshal(raw, &parts)
		for _, p := range parts {
			text += p.Text
		}
	}
	text = strings.Trim(strings.TrimSpace(text), `"'`)
	if text == "" {
		return "", errors.New("Mistral returned an empty caption")
	}
	if len(text) > 2000 {
		text = text[:2000]
	}
	return text, nil
}
