package gmail

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"path/filepath"
	"testing"

	"frequency/core/internal/store"
)

func TestWalkParts(t *testing.T) {
	enc := func(s string) string { return base64.URLEncoding.EncodeToString([]byte(s)) }
	raw := `{"payload":{"mimeType":"multipart/mixed","parts":[
	  {"mimeType":"multipart/alternative","parts":[
	    {"mimeType":"text/plain","headers":[{"name":"Content-Type","value":"text/plain; charset=\"UTF-8\""}],"body":{"data":"` + enc("Hi there") + `"}},
	    {"mimeType":"text/html","body":{"data":"` + enc("<p>Hi <b>there</b></p>") + `"}}]},
	  {"mimeType":"application/pdf","filename":"deck.pdf","body":{"attachmentId":"ATT1","size":1234}},
	  {"mimeType":"image/png","filename":"logo.png","headers":[{"name":"Content-ID","value":"<logo@x>"}],"body":{"attachmentId":"ATT2","size":99}}
	]}}`
	var m message
	if err := json.Unmarshal([]byte(raw), &m); err != nil {
		t.Fatal(err)
	}
	var b store.MailBody
	walkParts(&m.Payload, &b)
	if b.Text != "Hi there" || b.HTML != "<p>Hi <b>there</b></p>" {
		t.Fatalf("bodies = %q / %q", b.Text, b.HTML)
	}
	if len(b.Attachments) != 2 || b.Attachments[0].Ref != "ATT1" || !b.Attachments[1].Inline || b.Attachments[1].CID != "logo@x" {
		t.Fatalf("attachments = %+v", b.Attachments)
	}
}

func TestLatin1Charset(t *testing.T) {
	if s := decodeCharset([]byte{'c', 'a', 'f', 0xe9}, "iso-8859-1"); s != "café" {
		t.Fatalf("decoded %q", s)
	}
}

func TestShouldNotify(t *testing.T) {
	cases := []struct {
		name   string
		live   bool
		fromMe bool
		labels []string
		want   bool
	}{
		{"inbox unread primary", true, false, []string{"INBOX", "UNREAD"}, true},
		{"inbox unread updates", true, false, []string{"UNREAD", "IMPORTANT", "CATEGORY_UPDATES", "INBOX"}, true},
		{"inbox unread social", true, false, []string{"UNREAD", "CATEGORY_SOCIAL", "INBOX"}, true},
		{"inbox unread promotions", true, false, []string{"UNREAD", "CATEGORY_PROMOTIONS", "INBOX"}, true},
		{"inbox unread forums", true, false, []string{"UNREAD", "CATEGORY_FORUMS", "INBOX"}, true},
		{"already read", true, false, []string{"IMPORTANT", "CATEGORY_UPDATES", "INBOX"}, false},
		{"archived (no inbox)", true, false, []string{"UNREAD", "CATEGORY_UPDATES"}, false},
		{"spam", true, false, []string{"INBOX", "UNREAD", "SPAM"}, false},
		{"trash", true, false, []string{"INBOX", "UNREAD", "TRASH"}, false},
		{"from me", true, true, []string{"INBOX", "UNREAD", "SENT"}, false},
		{"not live (initial import)", false, false, []string{"INBOX", "UNREAD"}, false},
	}
	for _, tc := range cases {
		if got := shouldNotify(tc.live, tc.fromMe, tc.labels); got != tc.want {
			t.Errorf("%s: shouldNotify = %v, want %v", tc.name, got, tc.want)
		}
	}
}

type notifyCaptureSink struct {
	st      *store.Store
	dataDir string
	notified []struct {
		accountID, chatID, msgID int64
		archived                 int
		unread                   int
	}
}

func (s *notifyCaptureSink) Store() *store.Store                     { return s.st }
func (s *notifyCaptureSink) ChatsChanged(...int64)                   {}
func (s *notifyCaptureSink) AccountState(int64, string, string)      {}
func (s *notifyCaptureSink) DataDir() string                         { return s.dataDir }
func (s *notifyCaptureSink) UICall(string, any, any) error           { return nil }
func (s *notifyCaptureSink) Notify(accountID, chatID, msgID int64) {
	var archived, unread int
	_ = s.st.DB.QueryRow(`SELECT archived, unread FROM chats WHERE id = ?`, chatID).Scan(&archived, &unread)
	s.notified = append(s.notified, struct {
		accountID, chatID, msgID int64
		archived                 int
		unread                   int
	}{accountID, chatID, msgID, archived, unread})
}

func TestIngestUnarchivesAndNotifiesCategoryUpdates(t *testing.T) {
	dir := t.TempDir()
	st, err := store.New(filepath.Join(dir, "f.db"), bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acctID, err := st.UpsertAccount(ctx, "gmail", "creator@example.com", "creator@example.com")
	if err != nil {
		t.Fatal(err)
	}
	// Pre-create an archived thread (e.g. user archived an earlier email in this thread).
	chatID, err := st.UpsertChat(ctx, acctID, store.ChatInfo{RemoteID: "thr-1", Kind: "mail_thread", Title: "New message"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.DB.ExecContext(ctx, `UPDATE chats SET archived = 1, unread = 0 WHERE id = ?`, chatID); err != nil {
		t.Fatal(err)
	}
	sink := &notifyCaptureSink{st: st, dataDir: dir}
	g := &Connector{acct: store.Account{ID: acctID, RemoteID: "creator@example.com"}, sink: sink}
	msg := &message{
		ID:           "msg-2",
		ThreadID:     "thr-1",
		LabelIDs:     []string{"UNREAD", "IMPORTANT", "CATEGORY_UPDATES", "INBOX"},
		Snippet:      "You have a new message",
		InternalDate: "1797846731000",
		Payload: part{Headers: []header{
			{Name: "From", Value: "no-reply@example.com"},
			{Name: "Subject", Value: "New message"},
		}},
	}
	g.ingest(ctx, msg, true, false)
	if len(sink.notified) != 1 {
		t.Fatalf("expected 1 notification, got %d", len(sink.notified))
	}
	got := sink.notified[0]
	if got.archived != 0 {
		t.Fatalf("chat was still archived=%d when Notify fired", got.archived)
	}
	if got.unread < 1 {
		t.Fatalf("chat had unread=%d when Notify fired, want >= 1", got.unread)
	}
}
