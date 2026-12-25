// Package mailfmt builds and parses RFC 5322 messages for every mail connector (Gmail and IMAP).
package mailfmt

import (
	"bytes"
	"errors"
	"fmt"
	"html"
	"io"
	"mime"
	"net/mail"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	_ "github.com/emersion/go-message/charset" // decode non-UTF-8 charsets
	gomail "github.com/emersion/go-message/mail"
	"golang.org/x/sys/unix"

	"frequency/core/internal/store"
)

// Original is what a reply/forward needs to know about the message it answers.
type Original struct {
	RFCID   string
	Refs    string
	Subject string
	From    string
	Date    time.Time
	Text    string
}

type Compose struct {
	From    string
	To      []string
	Cc      []string
	Bcc     []string
	Subject string
	Text    string
	HTML    string
	Files   []string
	Reply   *Original // threading headers
	Forward *Original // quoted below the new text
}

func parseList(list []string) []*gomail.Address {
	var out []*gomail.Address
	for _, s := range list {
		s = strings.TrimSpace(s)
		if s == "" {
			continue
		}
		if a, err := mail.ParseAddress(s); err == nil {
			out = append(out, &gomail.Address{Name: a.Name, Address: a.Address})
		} else {
			out = append(out, &gomail.Address{Address: s})
		}
	}
	return out
}

// Build returns the raw message and its Message-ID.
func Build(c Compose) ([]byte, string, error) {
	var h gomail.Header
	h.SetDate(time.Now())
	from := parseList([]string{c.From})
	if len(from) == 0 {
		return nil, "", fmt.Errorf("missing From address")
	}
	h.SetAddressList("From", from)
	if to := parseList(c.To); len(to) > 0 {
		h.SetAddressList("To", to)
	}
	if cc := parseList(c.Cc); len(cc) > 0 {
		h.SetAddressList("Cc", cc)
	}
	if bcc := parseList(c.Bcc); len(bcc) > 0 {
		h.SetAddressList("Bcc", bcc)
	}
	h.SetSubject(c.Subject)
	if err := h.GenerateMessageID(); err != nil {
		return nil, "", err
	}
	msgID, _ := h.MessageID()
	if c.Reply != nil && c.Reply.RFCID != "" {
		id := strings.Trim(c.Reply.RFCID, "<>")
		h.Set("In-Reply-To", "<"+id+">")
		refs := strings.TrimSpace(c.Reply.Refs + " <" + id + ">")
		h.Set("References", refs)
	}
	h.Set("User-Agent", "Frequency")

	text, htmlBody := c.Text, c.HTML
	if c.Forward != nil {
		quoted := fmt.Sprintf("\n\n---------- Forwarded message ---------\nFrom: %s\nDate: %s\nSubject: %s\n\n%s",
			c.Forward.From, c.Forward.Date.Format(time.RFC1123Z), c.Forward.Subject, c.Forward.Text)
		text += quoted
		if htmlBody != "" {
			htmlBody = appendHTMLFragment(htmlBody, "<br><br>"+TextToHTML(quoted))
		}
	} else if c.Reply != nil && c.Reply.Text != "" {
		q := "\n\nOn " + c.Reply.Date.Format("Mon, Jan 2, 2006 at 3:04 PM") + ", " + c.Reply.From + " wrote:\n" + quote(c.Reply.Text)
		text += q
		if htmlBody != "" {
			htmlBody = appendHTMLFragment(htmlBody, `<br><br><blockquote style="margin:0 0 0 .8ex;border-left:1px solid #ccc;padding-left:1ex">`+
				TextToHTML(c.Reply.Text)+`</blockquote>`)
		}
	}

	var buf bytes.Buffer
	mw, err := gomail.CreateWriter(&buf, h)
	if err != nil {
		return nil, "", err
	}
	iw, err := mw.CreateInline()
	if err != nil {
		return nil, "", err
	}
	writePart := func(ct, body string) error {
		var ph gomail.InlineHeader
		ph.SetContentType(ct, map[string]string{"charset": "utf-8"})
		ph.Set("Content-Transfer-Encoding", "quoted-printable")
		w, err := iw.CreatePart(ph)
		if err != nil {
			return err
		}
		if _, err := io.WriteString(w, body); err != nil {
			return err
		}
		return w.Close()
	}
	if err := writePart("text/plain", text); err != nil {
		return nil, "", err
	}
	if htmlBody != "" {
		if err := writePart("text/html", htmlBody); err != nil {
			return nil, "", err
		}
	}
	if err := iw.Close(); err != nil {
		return nil, "", err
	}
	for _, f := range c.Files {
		data, err := os.ReadFile(f)
		if err != nil {
			return nil, "", fmt.Errorf("attachment %s: %w", filepath.Base(f), err)
		}
		var ah gomail.AttachmentHeader
		ct := mime.TypeByExtension(filepath.Ext(f))
		if ct == "" {
			ct = "application/octet-stream"
		}
		ah.SetContentType(ct, nil)
		ah.SetFilename(filepath.Base(f))
		w, err := mw.CreateAttachment(ah)
		if err != nil {
			return nil, "", err
		}
		w.Write(data)
		w.Close()
	}
	if err := mw.Close(); err != nil {
		return nil, "", err
	}
	return buf.Bytes(), msgID, nil
}

func quote(s string) string {
	lines := strings.Split(strings.TrimRight(s, "\n"), "\n")
	for i, l := range lines {
		lines[i] = "> " + l
	}
	return strings.Join(lines, "\n")
}

// appendHTMLFragment inserts quoted reply/forward HTML inside </body> when htmlBody is a full document.
func appendHTMLFragment(doc, fragment string) string {
	lower := strings.ToLower(doc)
	if idx := strings.LastIndex(lower, "</body>"); idx >= 0 {
		wrapped := `<div style="max-width:560px;margin:0 auto 24px;padding:0 12px;font:13px/1.5 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;color:#6b7280">` + fragment + `</div>`
		return doc[:idx] + wrapped + doc[idx:]
	}
	return doc + fragment
}

// Parsed is a fully decoded message.
type Parsed struct {
	Header store.MailMeta
	Date   time.Time
	Body   store.MailBody
	Files  []ParsedFile // attachment bytes (IMAP saves these on fetch)
}

type ParsedFile struct {
	store.MailAttachment
	Data []byte
}

// Parse decodes a raw RFC 5322 message (charset- and transfer-encoding aware).
func Parse(raw []byte) (Parsed, error) {
	var p Parsed
	mr, err := gomail.CreateReader(bytes.NewReader(raw))
	if err != nil && mr == nil {
		return p, err
	}
	h := mr.Header
	p.Header.Subject, _ = h.Subject()
	if from, err := h.AddressList("From"); err == nil && len(from) > 0 {
		p.Header.From = from[0].String()
	}
	p.Header.To = addrStrings(h, "To")
	p.Header.Cc = addrStrings(h, "Cc")
	if rt := addrStrings(h, "Reply-To"); len(rt) > 0 {
		p.Header.ReplyTo = rt[0]
	}
	p.Header.RFCID, _ = h.MessageID()
	p.Header.Refs = h.Get("References")
	p.Date, _ = h.Date()
	for {
		part, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			break // keep what we have from a malformed message
		}
		switch ph := part.Header.(type) {
		case *gomail.InlineHeader:
			ct, params, _ := ph.ContentType()
			b, _ := io.ReadAll(io.LimitReader(part.Body, 4<<20))
			switch {
			case ct == "text/plain" && p.Body.Text == "":
				p.Body.Text = string(b)
			case ct == "text/html" && p.Body.HTML == "":
				p.Body.HTML = string(b)
			case strings.HasPrefix(ct, "image/"):
				cid := strings.Trim(ph.Get("Content-Id"), "<>")
				name := params["name"]
				p.Files = append(p.Files, ParsedFile{store.MailAttachment{Name: name, Mime: ct, Size: int64(len(b)), Inline: true, CID: cid}, b})
			}
		case *gomail.AttachmentHeader:
			name, _ := ph.Filename()
			ct, _, _ := ph.ContentType()
			b, _ := io.ReadAll(io.LimitReader(part.Body, 50<<20))
			p.Files = append(p.Files, ParsedFile{store.MailAttachment{Name: name, Mime: ct, Size: int64(len(b))}, b})
		}
	}
	if p.Body.Text == "" && p.Body.HTML != "" {
		p.Body.Text = HTMLToText(p.Body.HTML)
	}
	p.Header.Snippet = Snippet(p.Body.Text)
	return p, nil
}

func addrStrings(h gomail.Header, key string) []string {
	list, err := h.AddressList(key)
	if err != nil {
		return nil
	}
	out := make([]string, 0, len(list))
	for _, a := range list {
		out = append(out, a.String())
	}
	return out
}

var (
	reBlock   = regexp.MustCompile(`(?is)<(script|style|head)[^>]*>.*?</(script|style|head)>`)
	reBreak   = regexp.MustCompile(`(?i)<(br|/p|/div|/tr|/li|/h[1-6])[^>]*>`)
	reTag     = regexp.MustCompile(`(?s)<[^>]+>`)
	reSpaces  = regexp.MustCompile(`[ \t\x{00a0}]+`)
	reNewline = regexp.MustCompile(`\n\s*\n\s*\n+`)
)

// HTMLToText is a small, safe tag stripper for search indexing and previews.
func HTMLToText(s string) string {
	s = reBlock.ReplaceAllString(s, "")
	s = reBreak.ReplaceAllString(s, "\n")
	s = reTag.ReplaceAllString(s, "")
	s = html.UnescapeString(s)
	s = reSpaces.ReplaceAllString(s, " ")
	s = reNewline.ReplaceAllString(s, "\n\n")
	return strings.TrimSpace(s)
}

func TextToHTML(s string) string {
	return strings.ReplaceAll(html.EscapeString(s), "\n", "<br>")
}

func Snippet(text string) string {
	s := strings.Join(strings.Fields(text), " ")
	if r := []rune(s); len(r) > 200 {
		s = string(r[:200])
	}
	return s
}

// CleanSubject drops Re:/Fwd: prefixes (thread titles, IMAP threading).
func CleanSubject(s string) string {
	for {
		t := strings.TrimSpace(s)
		l := strings.ToLower(t)
		trimmed := false
		for _, p := range []string{"re:", "fwd:", "fw:", "aw:", "sv:"} {
			if strings.HasPrefix(l, p) {
				t = t[len(p):]
				trimmed = true
				break
			}
		}
		s = t
		if !trimmed {
			return strings.TrimSpace(s)
		}
	}
}

// SaveFile writes attachment bytes into the core's cache dir and returns the path.
func SaveFile(dir string, messageID int64, name string, data []byte) (string, error) {
	if name == "" {
		name = "attachment"
	}
	name = strings.NewReplacer("/", "_", "\\", "_", "..", "_").Replace(name)
	d := filepath.Join(dir, "attachments", fmt.Sprint(messageID))
	if err := os.MkdirAll(d, 0o700); err != nil {
		return "", err
	}
	p := filepath.Join(d, name)
	return p, os.WriteFile(p, data, 0o600)
}

// CopyFile puts a private copy of src next to a message's other files. On the Mac's own disk this
// is instant and takes no extra space (an APFS clone), however big the file; otherwise it streams.
func CopyFile(dir string, messageID int64, name, src string) (string, error) {
	d := filepath.Join(dir, "attachments", fmt.Sprint(messageID))
	if err := os.MkdirAll(d, 0o700); err != nil {
		return "", err
	}
	name = strings.NewReplacer("/", "_", "\\", "_", "..", "_").Replace(name)
	if name == "" {
		name = "attachment"
	}
	p := filepath.Join(d, name)
	for n := 2; ; n++ { // two files with the same name in one message keep both
		if _, err := os.Lstat(p); errors.Is(err, os.ErrNotExist) {
			break
		}
		e := filepath.Ext(name)
		p = filepath.Join(d, fmt.Sprintf("%s %d%s", strings.TrimSuffix(name, e), n, e))
	}
	if unix.Clonefile(src, p, 0) == nil {
		return p, os.Chmod(p, 0o600)
	}
	in, err := os.Open(src)
	if err != nil {
		return "", err
	}
	defer in.Close()
	out, err := os.OpenFile(p, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return "", err
	}
	if _, err = io.Copy(out, in); err == nil {
		err = out.Close()
	} else {
		_ = out.Close()
	}
	if err != nil {
		_ = os.Remove(p)
		return "", err
	}
	return p, nil
}

// IsBounce: is this the mail server telling you an email you sent didn't arrive? (Gmail's
// "Mail Delivery Subsystem", Outlook's "Undeliverable:", Exim's "Mail delivery failed"…)
// "Delayed" notices are not failures — the server is still trying.
func IsBounce(from, subject string) bool {
	f, s := strings.ToLower(from), strings.ToLower(subject)
	if strings.Contains(s, "delay") || strings.Contains(s, "relayed") || strings.Contains(s, "delivered:") {
		return false
	}
	if strings.Contains(f, "mailer-daemon@") || strings.Contains(f, "postmaster@") {
		return true
	}
	for _, p := range []string{"delivery status notification (failure)", "undeliverable", "undelivered mail",
		"mail delivery failed", "returned mail", "delivery failure", "failure notice"} {
		if strings.HasPrefix(s, p) {
			return true
		}
	}
	return false
}

// Domains lists the distinct domains of some addresses ("gmail.com,outlook.com"), for logs.
func Domains(list []string) string {
	seen := map[string]bool{}
	var out []string
	for _, a := range parseList(list) {
		d := "?"
		if i := strings.LastIndex(a.Address, "@"); i >= 0 {
			d = strings.ToLower(a.Address[i+1:])
		}
		if !seen[d] {
			seen[d] = true
			out = append(out, d)
		}
	}
	return strings.Join(out, ",")
}

// BadAddress returns the first recipient that can't be a real address ("lee@gmail", "lee gmail.com"),
// or "" when they all look fine. Catches typos before Gmail accepts them and they bounce.
func BadAddress(list []string) string {
	for _, s := range list {
		s = strings.TrimSpace(s)
		if s == "" {
			continue
		}
		addr := s
		if a, err := mail.ParseAddress(s); err == nil {
			addr = a.Address
		} else {
			return s
		}
		at := strings.LastIndex(addr, "@")
		if at <= 0 || !strings.Contains(addr[at+1:], ".") || strings.HasSuffix(addr, ".") {
			return s
		}
	}
	return ""
}
