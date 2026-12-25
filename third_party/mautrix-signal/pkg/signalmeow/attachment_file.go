// Frequency addition: sends a file from disk without holding it in memory, reports progress, and
// carries on from where it stopped when the connection drops (TUS, as Signal Desktop does in
// ts/util/uploads/tusProtocol.node.ts).

package signalmeow

import (
	"bufio"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/random"

	"go.mau.fi/mautrix-signal/pkg/signalmeow/protobuf/signalpb"
	"go.mau.fi/mautrix-signal/pkg/signalmeow/web"
)

// ErrAttachmentTooLarge: Signal's server won't take a file of this size.
var ErrAttachmentTooLarge = errors.New("attachment is larger than Signal accepts")

// UploadStatusError is an HTTP refusal from Signal while uploading an attachment.
type UploadStatusError struct {
	Step   string
	Status int
}

func (e *UploadStatusError) Error() string {
	return fmt.Sprintf("%s returned HTTP %d", e.Step, e.Status)
}

var (
	// How long one request may go without a single byte moving before it is dropped and resumed.
	uploadStall = 30 * time.Second
	// How long the server may take to answer once every byte is sent.
	uploadAnswer = 60 * time.Second
	// Waits between tries that moved nothing. A try that did move bytes starts the list again.
	uploadWaits = []time.Duration{time.Second, 2 * time.Second, 3 * time.Second, 5 * time.Second, 8 * time.Second, 13 * time.Second, 21 * time.Second}
)

// PendingAttachment is one file on its way to Signal: the encrypted copy on disk, and how far it got.
// Calling Upload again after an error continues the same upload. Not safe for concurrent use.
type PendingAttachment struct {
	file      *os.File
	keys      []byte
	digest    []byte
	plainSize int64
	size      int64 // encrypted size
	form      *attachmentV4UploadAttributes
	started   bool // the server may already hold some of it
	offset    int64
	done      bool
	http      *http.Client // tests only; nil = Signal's client
	getForm   func(ctx context.Context, size int64) (*attachmentV4UploadAttributes, error)
}

func paddedAttachmentSize(n int64) int64 {
	if n <= 541 {
		return 541
	}
	p := int64(math.Floor(math.Pow(1.05, math.Ceil(math.Log(float64(n))/math.Log(1.05)))))
	return max(p, n) // rounding must never cut the file short
}

// zeros yields endless zero bytes (Signal's size padding).
type zeros struct{}

func (zeros) Read(p []byte) (int, error) { clear(p); return len(p), nil }

// PrepareAttachment encrypts path into a temporary file in tempDir. Close removes that file.
func (cli *Client) PrepareAttachment(ctx context.Context, path, tempDir string) (*PendingAttachment, error) {
	p, err := prepareAttachment(ctx, path, tempDir)
	if err != nil {
		return nil, err
	}
	p.getForm = cli.attachmentForm
	return p, nil
}

func prepareAttachment(ctx context.Context, path, tempDir string) (_ *PendingAttachment, err error) {
	src, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer src.Close()
	st, err := src.Stat()
	if err != nil {
		return nil, err
	}
	if st.Size() > math.MaxUint32 {
		return nil, ErrAttachmentTooLarge
	}
	dst, err := os.CreateTemp(tempDir, "signal-*.enc")
	if err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			_ = dst.Close()
			_ = os.Remove(dst.Name())
		}
	}()
	p := &PendingAttachment{file: dst, keys: random.Bytes(64), plainSize: st.Size()}
	block, err := aes.NewCipher(p.keys[:32])
	if err != nil {
		return nil, err
	}
	iv := random.Bytes(aes.BlockSize)
	mac := hmac.New(sha256.New, p.keys[32:])
	digest := sha256.New()
	buffered := bufio.NewWriterSize(dst, 256<<10)
	out := io.MultiWriter(buffered, digest)
	body := io.MultiWriter(out, mac)
	if _, err = body.Write(iv); err != nil {
		return nil, err
	}
	padded := paddedAttachmentSize(p.plainSize)
	plain := io.MultiReader(io.LimitReader(src, p.plainSize), io.LimitReader(zeros{}, padded-p.plainSize))
	n, err := encryptCBC(ctx, cipher.NewCBCEncrypter(block, iv), plain, body)
	if err != nil {
		return nil, err
	}
	if n != padded {
		return nil, fmt.Errorf("the file changed while it was being read (%d of %d bytes)", n, padded)
	}
	if _, err = out.Write(mac.Sum(nil)); err != nil {
		return nil, err
	}
	if err = buffered.Flush(); err != nil {
		return nil, err
	}
	p.digest = digest.Sum(nil)
	end, err := dst.Stat()
	if err != nil {
		return nil, err
	}
	p.size = end.Size()
	return p, nil
}

// encryptCBC encrypts src with PKCS#7 padding and returns how many plain bytes it read.
func encryptCBC(ctx context.Context, mode cipher.BlockMode, src io.Reader, dst io.Writer) (int64, error) {
	buf := make([]byte, 256<<10)
	var total int64
	for {
		if err := ctx.Err(); err != nil {
			return total, err
		}
		n, err := io.ReadFull(src, buf)
		total += int64(n)
		last := errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF)
		if err != nil && !last {
			return total, err
		}
		chunk := buf[:n]
		if last {
			pad := aes.BlockSize - n%aes.BlockSize
			for range pad {
				chunk = append(chunk, byte(pad))
			}
		}
		mode.CryptBlocks(chunk, chunk)
		if _, err := dst.Write(chunk); err != nil {
			return total, err
		}
		if last {
			return total, nil
		}
	}
}

// Size is how many bytes have to go up.
func (p *PendingAttachment) Size() int64 { return p.size }

// Close throws away the encrypted copy.
func (p *PendingAttachment) Close() {
	if p.file != nil {
		_ = p.file.Close()
		_ = os.Remove(p.file.Name())
		p.file = nil
	}
}

func (p *PendingAttachment) pointer() *signalpb.AttachmentPointer {
	size := uint32(p.plainSize)
	cdn := p.form.Cdn
	return &signalpb.AttachmentPointer{
		AttachmentIdentifier: &signalpb.AttachmentPointer_CdnKey{CdnKey: p.form.Key},
		Key:                  p.keys, Digest: p.digest, Size: &size, CdnNumber: &cdn,
	}
}

func (cli *Client) attachmentForm(ctx context.Context, size int64) (*attachmentV4UploadAttributes, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	resp, err := cli.AuthedWS.SendRequest(ctx, http.MethodGet, fmt.Sprintf("/v4/attachments/form/upload?uploadLength=%d", size), nil, nil)
	if err != nil {
		return nil, fmt.Errorf("failed to request upload attributes: %w", err)
	}
	if s := int(resp.GetStatus()); s < 200 || s >= 300 {
		return nil, &UploadStatusError{"upload form", s}
	}
	var form attachmentV4UploadAttributes
	if err := web.DecodeWSResponseBody(ctx, &form, resp); err != nil {
		return nil, fmt.Errorf("failed to decode upload attributes: %w", err)
	}
	return &form, nil
}

// Upload sends the file, calling progress (may be nil) with the bytes the server should have by now.
// When the connection drops it asks Signal how much arrived and sends only the rest.
func (p *PendingAttachment) Upload(ctx context.Context, progress func(sent, total int64)) (*signalpb.AttachmentPointer, error) {
	if progress == nil {
		progress = func(int64, int64) {}
	}
	log := zerolog.Ctx(ctx)
	idle, restarts := 0, 0
	for !p.done {
		before := p.offset
		err := p.try(ctx, progress)
		if err == nil {
			break
		}
		if ctx.Err() != nil {
			return nil, context.Cause(ctx)
		}
		if refused := (*UploadStatusError)(nil); errors.As(err, &refused) {
			switch s := refused.Status; {
			case s == http.StatusRequestEntityTooLarge:
				return nil, ErrAttachmentTooLarge
			case s == http.StatusTooManyRequests, p.form == nil && s < 500:
				return nil, err
			case s < 500 && s != http.StatusConflict && s != http.StatusRequestTimeout:
				// This upload slot is no longer good (expired or unknown): ask for a new one.
				if restarts++; restarts > 2 {
					return nil, err
				}
				p.form, p.started, p.offset = nil, false, 0
			}
		}
		if p.offset > before {
			idle = 0
		}
		if idle >= len(uploadWaits) {
			return nil, err
		}
		log.Warn().Err(err).Int64("sent", p.offset).Int64("size", p.size).Msg("Attachment upload interrupted, continuing it")
		timer := time.NewTimer(uploadWaits[idle])
		idle++
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, context.Cause(ctx)
		case <-timer.C:
		}
	}
	p.done = true
	progress(p.size, p.size)
	return p.pointer(), nil
}

// try makes one go at sending what is missing. nil = the server has all of it.
func (p *PendingAttachment) try(ctx context.Context, progress func(sent, total int64)) error {
	if p.form == nil {
		form, err := p.getForm(ctx, p.size)
		if err != nil {
			return err
		}
		if form.Headers == nil {
			form.Headers = map[string]string{}
		}
		p.form = form
	}
	if p.form.Cdn != 3 {
		return p.legacy(ctx, progress)
	}
	if p.started {
		resp, err := p.do(ctx, http.MethodHead, p.form.SignedUploadLocation+"/"+p.form.Key, nil, 0, nil)
		if err != nil {
			return err
		}
		switch {
		case resp.StatusCode == http.StatusNotFound: // nothing arrived at all
			p.started, p.offset = false, 0
		case resp.StatusCode < 200 || resp.StatusCode >= 300:
			return &UploadStatusError{"upload status", resp.StatusCode}
		default:
			have, err := strconv.ParseInt(resp.Header.Get("Upload-Offset"), 10, 64)
			if err != nil || have < 0 || have > p.size {
				return fmt.Errorf("upload status had no usable offset (%q)", resp.Header.Get("Upload-Offset"))
			}
			p.offset = have
			progress(have, p.size)
			if have == p.size {
				return nil
			}
		}
	}
	method, url, extra := http.MethodPatch, p.form.SignedUploadLocation+"/"+p.form.Key, map[string]string{"Upload-Offset": strconv.FormatInt(p.offset, 10)}
	if !p.started {
		p.started, p.offset = true, 0
		method, url = http.MethodPost, p.form.SignedUploadLocation
		extra = map[string]string{
			"Upload-Length":   strconv.FormatInt(p.size, 10),
			"Upload-Metadata": "filename " + base64.StdEncoding.EncodeToString([]byte(p.form.Key)),
		}
	}
	resp, err := p.do(ctx, method, url, extra, p.offset, progress)
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &UploadStatusError{"upload", resp.StatusCode}
	}
	// A server that closed the request early says how far it got; the next try sends the rest.
	if have, err := strconv.ParseInt(resp.Header.Get("Upload-Offset"), 10, 64); err == nil && have < p.size {
		return fmt.Errorf("upload stopped at %d of %d bytes", have, p.size)
	}
	return nil
}

// legacy is the older storage (cdn2): no resuming, a dropped upload starts again.
func (p *PendingAttachment) legacy(ctx context.Context, progress func(sent, total int64)) error {
	resp, err := p.do(ctx, http.MethodPost, p.form.SignedUploadLocation, nil, 0, nil)
	if err != nil {
		return err
	} else if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &UploadStatusError{"allocate", resp.StatusCode}
	}
	resp, err = p.do(ctx, http.MethodPut, resp.Header.Get("Location"), nil, 0, progress)
	if err != nil {
		return err
	} else if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return &UploadStatusError{"upload", resp.StatusCode}
	}
	return nil
}

var errUploadStalled = errors.New("the upload stopped moving")

// countingReader reports bytes as they leave and keeps the stall timer from firing.
type countingReader struct {
	r    io.Reader
	sent int64
	move func(sent int64)
}

func (c *countingReader) Read(b []byte) (int, error) {
	n, err := c.r.Read(b)
	if n > 0 {
		c.sent += int64(n)
		c.move(c.sent)
	}
	return n, err
}

// do sends one request. With progress set, the body is the file from offset on.
func (p *PendingAttachment) do(ctx context.Context, method, url string, extra map[string]string, offset int64, progress func(sent, total int64)) (*http.Response, error) {
	rctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	var left int64
	var body io.Reader
	stall := time.AfterFunc(uploadStall, func() { cancel(errUploadStalled) })
	defer stall.Stop()
	var over atomic.Bool
	defer over.Store(true) // the transport may read a little longer than the request lives
	if progress != nil {
		left = p.size - offset
		body = &countingReader{r: io.NewSectionReader(p.file, offset, left), move: func(sent int64) {
			if over.Load() {
				return
			}
			if sent >= left {
				stall.Reset(uploadAnswer)
			} else {
				stall.Reset(uploadStall)
			}
			progress(offset+sent, p.size)
		}}
	}
	req, err := http.NewRequestWithContext(rctx, method, url, body)
	if err != nil {
		return nil, err
	}
	for k, v := range p.form.Headers {
		req.Header.Set(k, v)
	}
	for k, v := range extra {
		req.Header.Set(k, v)
	}
	if p.form.Cdn == 3 {
		req.Header.Set("Tus-Resumable", "1.0.0")
	}
	if progress != nil {
		req.ContentLength = left
		if p.form.Cdn == 3 {
			req.Header.Set("Content-Type", string(web.ContentTypeOffsetOctetStream))
		} else {
			req.Header.Set("Content-Type", string(web.ContentTypeOctetStream))
		}
	}
	req.Header.Set("User-Agent", web.UserAgent)
	req.Header.Set("X-Signal-Agent", web.SignalAgent)
	client := p.http
	if client == nil {
		client = web.SignalHTTPClient
	}
	resp, err := client.Do(req)
	if err != nil {
		if cause := context.Cause(rctx); cause != nil {
			err = cause
		}
		return nil, fmt.Errorf("failed to send upload request: %w", err)
	}
	web.CloseBody(resp)
	return resp, nil
}
