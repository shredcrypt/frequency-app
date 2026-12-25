package whatsapp

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"google.golang.org/protobuf/proto"

	"frequency/core/internal/connector"
	"frequency/core/internal/mailfmt"
)

const (
	maxFile  = 2 << 30  // WhatsApp's limit for documents
	maxVideo = 64 << 20 // above this a video travels as a document, in full quality
	maxPhoto = 16 << 20
)

var (
	// How long an upload may go without a byte moving before it is started again.
	uploadStall  = 40 * time.Second
	uploadAnswer = 90 * time.Second
	uploadWaits  = []time.Duration{time.Second, 3 * time.Second, 8 * time.Second}
)

var errStalled = errors.New("the upload stopped moving")

// uploadID is one message's file. The time is part of it, so a message can never pick up another's file.
type uploadID struct{ message, ts int64 }

// ---- progress and stall watching ----

type uploadKey struct{}

// uploadWatch follows one upload request's bytes.
type uploadWatch struct {
	moved func(sent, total int64)
	sent  atomic.Int64
}

// watchTransport counts the bytes of uploads that asked for it (the library only offers "send this").
type watchTransport struct{ base http.RoundTripper }

func (t watchTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	w, _ := req.Context().Value(uploadKey{}).(*uploadWatch)
	if w == nil || req.Body == nil || req.Method != http.MethodPost {
		return t.base.RoundTrip(req)
	}
	r := req.Clone(req.Context())
	r.Body = &watchedBody{ReadCloser: req.Body, w: w, total: req.ContentLength}
	r.GetBody = nil
	return t.base.RoundTrip(r)
}

type watchedBody struct {
	io.ReadCloser
	w     *uploadWatch
	total int64
}

func (b *watchedBody) Read(p []byte) (int, error) {
	if len(p) > 64<<10 {
		p = p[:64<<10] // small steps, so progress is smooth and a stall is noticed
	}
	n, err := b.ReadCloser.Read(p)
	if n > 0 {
		b.w.moved(b.w.sent.Add(int64(n)), b.total)
	}
	return n, err
}

// uploadFile encrypts and uploads path from disk (never the whole file in memory). A dropped or
// silent connection is tried again here, before the message's own retries.
func (w *Connector) uploadFile(ctx context.Context, path string, kind whatsmeow.MediaType, progress func(sent, total int64)) (whatsmeow.UploadResponse, error) {
	for try := 0; ; try++ {
		resp, err := w.uploadOnce(ctx, path, kind, progress)
		if err == nil || ctx.Err() != nil || try >= len(uploadWaits) || !w.cli.IsLoggedIn() {
			if ctx.Err() != nil {
				err = context.Cause(ctx)
			}
			return resp, err
		}
		slog.Warn("whatsapp upload interrupted, starting it again", "try", try+1, "err", err)
		timer := time.NewTimer(uploadWaits[try])
		select {
		case <-ctx.Done():
			timer.Stop()
			return resp, context.Cause(ctx)
		case <-timer.C:
		}
	}
}

func (w *Connector) uploadOnce(ctx context.Context, path string, kind whatsmeow.MediaType, progress func(sent, total int64)) (resp whatsmeow.UploadResponse, err error) {
	f, err := os.Open(path)
	if err != nil {
		return resp, err
	}
	defer f.Close()
	if err := os.MkdirAll(w.uploadDir(), 0o700); err != nil {
		return resp, err
	}
	tmp, err := os.CreateTemp(w.uploadDir(), "wa-*.enc")
	if err != nil {
		return resp, err
	}
	defer func() { _ = tmp.Close(); _ = os.Remove(tmp.Name()) }()
	uctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	// Encrypting a 2 GB file comes first and moves no bytes yet, so it gets time of its own.
	stall := time.AfterFunc(2*time.Minute, func() { cancel(errStalled) })
	defer stall.Stop()
	watch := &uploadWatch{moved: func(sent, total int64) {
		if uctx.Err() != nil {
			return
		}
		if sent >= total {
			stall.Reset(uploadAnswer)
		} else {
			stall.Reset(uploadStall)
		}
		progress(sent, total)
	}}
	resp, err = w.cli.UploadReader(context.WithValue(uctx, uploadKey{}, watch), f, tmp, kind)
	if err != nil && errors.Is(context.Cause(uctx), errStalled) {
		err = errStalled
	}
	return resp, err
}

// uploadDir holds the encrypted copies of files on their way out. Emptied at every start.
func (w *Connector) uploadDir() string {
	return filepath.Join(w.sink.DataDir(), "uploads", "whatsapp-"+strconv.FormatInt(w.acct.ID, 10))
}

// ---- the message around the file ----

// mediaMessage uploads one file and builds the message for it: photos and videos show in the chat,
// everything else (and videos WhatsApp phones may not be able to play) goes as a document, with a preview.
func (w *Connector) mediaMessage(ctx context.Context, out connector.Outgoing) (*waE2E.Message, error) {
	path := out.Files[0]
	m := out.FileMedia(0)
	st, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if st.Size() > maxFile {
		return nil, &connector.PlainError{Plain: filepath.Base(path) + " is too big for WhatsApp (it takes up to 2 GB per file)."}
	}
	shape := shapeFor(path, m.Mime, st.Size())
	kind := map[string]whatsmeow.MediaType{"image": whatsmeow.MediaImage, "video": whatsmeow.MediaVideo, "gif": whatsmeow.MediaVideo}[shape]
	if kind == "" {
		kind = whatsmeow.MediaDocument
	}
	up, err := w.uploadFile(ctx, path, kind, out.Progress)
	if err != nil {
		return nil, err
	}
	var info *waE2E.ContextInfo
	if out.ReplyTo != "" {
		info = w.quote(ctx, out.ChatRemoteID, out.ReplyTo)
	}
	return buildMedia(shape, filepath.Base(path), m, out.Text, up, info), nil
}

// shapeFor decides how a file travels: image, gif, video or document.
func shapeFor(path, mt string, size int64) string {
	switch {
	case mailfmt.IsGIF(path) && mt == "video/mp4":
		return "gif"
	case (mt == "image/jpeg" || mt == "image/png") && size <= maxPhoto:
		return "image"
	case mt == "video/mp4" && size <= maxVideo && playsEverywhere(path):
		return "video"
	}
	return "document"
}

func buildMedia(shape, name string, m connector.Media, caption string, up whatsmeow.UploadResponse, info *waE2E.ContextInfo) *waE2E.Message {
	var thumb []byte
	if m.Thumb != "" {
		if b, err := os.ReadFile(m.Thumb); err == nil && len(b) < 60<<10 { // it travels inside the message itself
			thumb = b
		}
	}
	var text *string
	if caption != "" {
		text = proto.String(caption)
	}
	var width, height *uint32
	if m.Width > 0 && m.Height > 0 {
		width, height = proto.Uint32(uint32(m.Width)), proto.Uint32(uint32(m.Height))
	}
	now := proto.Int64(time.Now().Unix())
	switch shape {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{
			Caption: text, Mimetype: proto.String(m.Mime), Width: width, Height: height, JPEGThumbnail: thumb, ContextInfo: info,
			URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, MediaKeyTimestamp: now,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: proto.Uint64(up.FileLength),
		}}
	case "video", "gif":
		v := &waE2E.VideoMessage{
			Caption: text, Mimetype: proto.String(m.Mime), Width: width, Height: height, JPEGThumbnail: thumb, ContextInfo: info,
			URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, MediaKeyTimestamp: now, StreamingSidecar: up.StreamingSidecar,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: proto.Uint64(up.FileLength),
		}
		if m.DurationMS > 0 {
			v.Seconds = proto.Uint32(uint32((m.DurationMS + 500) / 1000))
		}
		if shape == "gif" {
			v.GifPlayback = proto.Bool(true)
		}
		return &waE2E.Message{VideoMessage: v}
	}
	doc := &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{
		Caption: text, Mimetype: proto.String(m.Mime), FileName: proto.String(name), Title: proto.String(name), JPEGThumbnail: thumb, ContextInfo: info,
		URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, MediaKeyTimestamp: now,
		FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: proto.Uint64(up.FileLength),
	}}
	if text == nil {
		return doc
	}
	// WhatsApp's own apps wrap a document that has a caption; unwrapped, some phones drop the caption.
	return &waE2E.Message{DocumentWithCaptionMessage: &waE2E.FutureProofMessage{Message: doc}}
}

// playsEverywhere: H.264 video with AAC or no sound, the only kind every phone's WhatsApp can play
// inside the chat. Reads the MP4's index (moov), not the film itself.
func playsEverywhere(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var at int64
	var head [16]byte
	for range 64 {
		if _, err := f.ReadAt(head[:8], at); err != nil {
			return false
		}
		size, body := int64(binary.BigEndian.Uint32(head[:4])), int64(8)
		if size == 1 {
			if _, err := f.ReadAt(head[8:16], at+8); err != nil {
				return false
			}
			size, body = int64(binary.BigEndian.Uint64(head[8:16])), 16
		}
		if string(head[4:8]) == "moov" {
			if size == 0 || size > 32<<20 {
				return false
			}
			moov := make([]byte, size-body)
			if _, err := f.ReadAt(moov, at+body); err != nil {
				return false
			}
			has := func(kinds ...string) bool {
				for _, k := range kinds {
					if bytes.Contains(moov, []byte(k)) {
						return true
					}
				}
				return false
			}
			sound := bytes.Contains(moov, []byte("soun"))
			return has("avc1", "avc3") && !has("hvc1", "hev1", "dvh1", "dvhe", "av01", "vp09", "ap4h", "apcn") && (!sound || has("mp4a"))
		}
		if size < body {
			return false
		}
		at += size
	}
	return false
}

// messageID names a message from the message itself, so every try uses the same name and WhatsApp
// drops a second copy instead of delivering it twice.
func (w *Connector) messageID(out connector.Outgoing) types.MessageID {
	if out.TS == 0 {
		return w.cli.GenerateMessageID()
	}
	h := sha256.Sum256(fmt.Appendf(nil, "%s|%s|%d|%d", w.acct.RemoteID, out.ChatRemoteID, out.MessageID, out.TS))
	return types.MessageID(whatsmeow.WebMessageIDPrefix + strings.ToUpper(hex.EncodeToString(h[:9])))
}

// keepRef saves how to fetch the file again, should the local copy ever be lost.
func (w *Connector) keepRef(ctx context.Context, out connector.Outgoing, msg *waE2E.Message) {
	if inner := msg.GetDocumentWithCaptionMessage().GetMessage(); inner != nil {
		msg = inner
	}
	if ref, err := proto.Marshal(msg); err == nil {
		_, _ = w.sink.Store().DB.ExecContext(ctx, `UPDATE attachments SET remote_ref = ? WHERE message_id = ? AND local_path = ?`,
			base64.StdEncoding.EncodeToString(ref), out.MessageID, out.Files[0])
	}
}

// OnlyMe reports whether a chat has nobody in it but the account's owner. Asked live, never from memory.
func (w *Connector) OnlyMe(ctx context.Context, chatRemoteID string) (bool, error) {
	if w.cli == nil || !w.cli.IsLoggedIn() {
		return false, errors.New("WhatsApp isn't connected")
	}
	jid, err := types.ParseJID(chatRemoteID)
	if err != nil || jid.Server != types.GroupServer {
		return false, err
	}
	g, err := w.cli.GetGroupInfo(ctx, jid)
	if err != nil {
		return false, err
	}
	me, lid := w.cli.Store.GetJID().ToNonAD(), w.cli.Store.GetLID().ToNonAD()
	if len(g.Participants) != 1 || g.ParticipantCount > 1 {
		return false, nil
	}
	p := g.Participants[0]
	return p.JID.ToNonAD() == me || p.PhoneNumber.ToNonAD() == me || (!lid.IsEmpty() && (p.JID.ToNonAD() == lid || p.LID.ToNonAD() == lid)), nil
}
