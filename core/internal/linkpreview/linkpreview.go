// Package linkpreview fetches a page's title/description/image (Open Graph) once, with strict
// limits: http(s) only, no private/LAN addresses, 512 KB of HTML, 2 MB image, 6 s timeout.
// Results are cached in the encrypted DB; images are saved to disk and downscaled by the UI.
package linkpreview

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"html"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode"
)

type Preview struct {
	URL         string `json:"url"`
	Title       string `json:"title"`
	Description string `json:"description"`
	Site        string `json:"site"`
	ImagePath   string `json:"image_path"`
}

const schema = `CREATE TABLE IF NOT EXISTS link_previews (
	url TEXT PRIMARY KEY, title TEXT NOT NULL, description TEXT NOT NULL, site TEXT NOT NULL,
	image_path TEXT NOT NULL, fetched_at INTEGER NOT NULL)`

type inflightCall struct {
	done chan struct{}
	p    Preview
}

type Fetcher struct {
	db       *sql.DB
	dir      string
	hc       *http.Client
	mu       sync.Mutex
	inflight map[string]*inflightCall
}

func New(db *sql.DB, dataDir string) *Fetcher {
	_, _ = db.Exec(schema)
	dialer := &net.Dialer{Timeout: 4 * time.Second, Control: blockPrivate}
	return &Fetcher{db: db, dir: filepath.Join(dataDir, "previews"), inflight: map[string]*inflightCall{}, hc: &http.Client{
		Timeout: 6 * time.Second,
		Transport: &http.Transport{DialContext: dialer.DialContext, TLSHandshakeTimeout: 4 * time.Second,
			MaxIdleConns: 8, IdleConnTimeout: 30 * time.Second},
		CheckRedirect: func(r *http.Request, via []*http.Request) error {
			if len(via) >= 4 {
				return errors.New("too many redirects")
			}
			return nil
		},
	}}
}

// blockPrivate refuses connections to loopback, LAN and link-local addresses (no SSRF via a link).
func blockPrivate(network, address string, _ syscall.RawConn) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	ip := net.ParseIP(host)
	if ip == nil || ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() || ip.IsUnspecified() || ip.IsMulticast() {
		return errors.New("blocked address")
	}
	return nil
}

func (f *Fetcher) Get(ctx context.Context, raw string) (Preview, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return Preview{}, errors.New("not a web link")
	}
	var p Preview
	var fetched int64
	err = f.db.QueryRowContext(ctx, `SELECT url, title, description, site, image_path, fetched_at FROM link_previews WHERE url = ?`, raw).
		Scan(&p.URL, &p.Title, &p.Description, &p.Site, &p.ImagePath, &fetched)
	if err == nil {
		ttl := 30 * 24 * time.Hour
		if p.Title == "" && p.Description == "" && p.ImagePath == "" {
			ttl = time.Hour
		}
		if time.Since(time.UnixMilli(fetched)) < ttl {
			return p, nil
		}
	}

	f.mu.Lock()
	if call, ok := f.inflight[raw]; ok {
		f.mu.Unlock()
		select {
		case <-call.done:
			return call.p, nil
		case <-ctx.Done():
			return Preview{}, ctx.Err()
		}
	}
	call := &inflightCall{done: make(chan struct{})}
	f.inflight[raw] = call
	f.mu.Unlock()

	p = f.fetch(ctx, u)
	p.URL = raw
	if ctx.Err() == nil {
		_, _ = f.db.ExecContext(ctx, `INSERT INTO link_previews (url, title, description, site, image_path, fetched_at) VALUES (?, ?, ?, ?, ?, ?)
			ON CONFLICT (url) DO UPDATE SET title = excluded.title, description = excluded.description, site = excluded.site,
			image_path = excluded.image_path, fetched_at = excluded.fetched_at`, raw, p.Title, p.Description, p.Site, p.ImagePath, time.Now().UnixMilli())
	}

	call.p = p
	close(call.done)
	f.mu.Lock()
	delete(f.inflight, raw)
	f.mu.Unlock()
	return p, nil
}

var (
	reMeta    = regexp.MustCompile(`(?is)<meta\s+[^>]*>`)
	reAttr    = regexp.MustCompile(`(?is)(property|name|content)\s*=\s*("([^"]*)"|'([^']*)')`)
	reTitle   = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)
	reHeadEnd = regexp.MustCompile(`(?i)</head>`)
)

func readHTMLHead(r io.Reader) []byte {
	const maxRead = 512 << 10
	buf := make([]byte, 0, 32<<10)
	tmp := make([]byte, 32<<10)
	for len(buf) < maxRead {
		n, err := r.Read(tmp[:min(len(tmp), maxRead-len(buf))])
		if n > 0 {
			prev := len(buf)
			buf = append(buf, tmp[:n]...)
			// Check newly added region (with small overlap for split </head>).
			start := max(0, prev-8)
			if loc := reHeadEnd.FindIndex(buf[start:]); loc != nil {
				return buf[:start+loc[1]]
			}
		}
		if err != nil {
			break
		}
	}
	return buf
}

func (f *Fetcher) fetch(ctx context.Context, u *url.URL) Preview {
	p := Preview{Site: strings.TrimPrefix(u.Hostname(), "www.")}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15")
	req.Header.Set("Accept", "text/html")
	resp, err := f.hc.Do(req)
	if err != nil {
		return p
	}
	defer resp.Body.Close()
	if !strings.Contains(resp.Header.Get("Content-Type"), "html") {
		return p
	}
	head := readHTMLHead(resp.Body)
	meta := map[string]string{}
	for _, tag := range reMeta.FindAll(head, 200) {
		var key, content string
		for _, a := range reAttr.FindAllSubmatch(tag, -1) {
			v := string(a[3]) + string(a[4])
			switch strings.ToLower(string(a[1])) {
			case "property", "name":
				key = strings.ToLower(v)
			case "content":
				content = v
			}
		}
		if key != "" && content != "" {
			if _, seen := meta[key]; !seen {
				meta[key] = html.UnescapeString(content)
			}
		}
	}
	p.Title = first(meta["og:title"], meta["twitter:title"])
	if p.Title == "" {
		if m := reTitle.FindSubmatch(head); m != nil {
			p.Title = strings.TrimSpace(html.UnescapeString(string(bytes.TrimSpace(m[1]))))
		}
	}
	p.Description = first(meta["og:description"], meta["twitter:description"], meta["description"])
	if s := meta["og:site_name"]; s != "" {
		p.Site = s
	}
	if img := first(meta["og:image"], meta["twitter:image"]); img != "" {
		if iu, err := resp.Request.URL.Parse(img); err == nil && (iu.Scheme == "https" || iu.Scheme == "http") {
			p.ImagePath = f.saveImage(ctx, iu.String())
		}
	}
	p.Title = clip(p.Title, 160)
	p.Description = clip(p.Description, 300)
	return p
}

func (f *Fetcher) saveImage(ctx context.Context, src string) string {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, src, nil)
	resp, err := f.hc.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if !strings.HasPrefix(resp.Header.Get("Content-Type"), "image/") {
		return ""
	}
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if len(data) == 0 {
		return ""
	}
	sum := sha256.Sum256([]byte(src))
	if err := os.MkdirAll(f.dir, 0o700); err != nil {
		return ""
	}
	path := filepath.Join(f.dir, hex.EncodeToString(sum[:12]))
	if os.WriteFile(path, data, 0o600) != nil {
		return ""
	}
	return path
}

func first(v ...string) string {
	for _, s := range v {
		if s = strings.TrimSpace(s); s != "" {
			return s
		}
	}
	return ""
}

func clip(s string, n int) string {
	var b strings.Builder
	runeCount := 0
	inSpace := true
	needSpace := false
	for _, r := range s {
		if unicode.IsSpace(r) {
			if !inSpace {
				needSpace = true
			}
			inSpace = true
			continue
		}
		inSpace = false
		if needSpace {
			if runeCount >= n {
				b.WriteString("…")
				return b.String()
			}
			if b.Cap() == 0 {
				b.Grow(min(len(s), 256))
			}
			b.WriteByte(' ')
			runeCount++
			needSpace = false
		}
		if runeCount >= n {
			b.WriteString("…")
			return b.String()
		}
		if b.Cap() == 0 {
			b.Grow(min(len(s), 256))
		}
		b.WriteRune(r)
		runeCount++
	}
	return b.String()
}
