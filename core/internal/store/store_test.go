package store

import (
	"bytes"
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func testKey() []byte { return bytes.Repeat([]byte{7}, 32) }

func TestEncryptedAtRest(t *testing.T) {
	path := filepath.Join(t.TempDir(), "f.db")
	st, err := New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "imessage", "local", "iMessage")
	chat, _ := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "c1", Title: "Mom"})
	if _, _, err := st.InsertMessage(ctx, Message{ChatID: chat, RemoteID: "m1", TS: 1, Body: "secret pineapple"}); err != nil {
		t.Fatal(err)
	}
	st.DB.Exec(`PRAGMA wal_checkpoint(TRUNCATE)`)
	st.Close()

	raw, _ := os.ReadFile(path)
	if bytes.Contains(raw, []byte("SQLite format 3")) || bytes.Contains(raw, []byte("pineapple")) {
		t.Fatal("database file is readable without the key")
	}
	// Wrong key must fail.
	if _, err := New(path, bytes.Repeat([]byte{8}, 32)); err == nil {
		t.Fatal("opened with the wrong key")
	}
	// Right key reopens; FTS finds the message; duplicates are ignored; unread counted.
	st, err = New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if _, ins, _ := st.InsertMessage(ctx, Message{ChatID: chat, RemoteID: "m1", TS: 1, Body: "dup"}); ins {
		t.Fatal("duplicate remote id inserted")
	}
	var n int
	st.DB.QueryRow(`SELECT count(*) FROM messages_fts WHERE messages_fts MATCH 'pineap*'`).Scan(&n)
	if n != 1 {
		t.Fatalf("fts hits = %d", n)
	}
	var unread int
	st.DB.QueryRow(`SELECT unread FROM chats WHERE id = ?`, chat).Scan(&unread)
	if unread != 1 {
		t.Fatalf("unread = %d", unread)
	}
	if ok, err := st.ApplyReaction(ctx, chat, "m1", Reaction{Key: "❤️", Sender: "+1"}, false); !ok || err != nil {
		t.Fatalf("reaction: %v %v", ok, err)
	}
}

func TestMergeChats(t *testing.T) {
	st, err := New(filepath.Join(t.TempDir(), "m.db"), testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	a, _ := st.UpsertAccount(ctx, "whatsapp", "me", "")
	pn, _ := st.UpsertChat(ctx, a, ChatInfo{RemoteID: "1555@s.whatsapp.net", Title: "Mother"})
	lid, _ := st.UpsertChat(ctx, a, ChatInfo{RemoteID: "999@lid", Title: "Mother"})
	st.InsertMessage(ctx, Message{ChatID: pn, RemoteID: "A", TS: 1, Body: "old"})
	st.InsertMessage(ctx, Message{ChatID: lid, RemoteID: "A", TS: 1, Body: "old dup"})
	st.InsertMessage(ctx, Message{ChatID: lid, RemoteID: "B", TS: 5, Body: "newest"})
	if err := st.MergeChats(ctx, lid, pn); err != nil {
		t.Fatal(err)
	}
	var n int
	var preview string
	st.DB.QueryRow(`SELECT count(*) FROM messages WHERE chat_id = ?`, pn).Scan(&n)
	st.DB.QueryRow(`SELECT last_preview FROM chats WHERE id = ?`, pn).Scan(&preview)
	if n != 2 || preview != "newest" {
		t.Fatalf("merged %d messages, preview %q", n, preview)
	}
	if _, err := st.Chat(ctx, lid); err == nil {
		t.Fatal("duplicate chat not removed")
	}
}

func TestArchivedStaysArchived(t *testing.T) {
	st, err := New(filepath.Join(t.TempDir(), "a.db"), testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	a, _ := st.UpsertAccount(ctx, "signal", "me", "")
	c, _ := st.UpsertChat(ctx, a, ChatInfo{RemoteID: "x", Title: "Spam"})
	st.DB.Exec(`UPDATE chats SET archived = 1 WHERE id = ?`, c)
	st.InsertMessage(ctx, Message{ChatID: c, RemoteID: "1", TS: 1, Body: "hi"})
	var arch int
	st.DB.QueryRow(`SELECT archived FROM chats WHERE id = ?`, c).Scan(&arch)
	if arch != 1 {
		t.Fatal("archived chat came back by default")
	}
	st.SetSetting(ctx, "chat.unarchiveOnNew", "1")
	st.InsertMessage(ctx, Message{ChatID: c, RemoteID: "2", TS: 2, Body: "hi again"})
	st.DB.QueryRow(`SELECT archived FROM chats WHERE id = ?`, c).Scan(&arch)
	if arch != 0 {
		t.Fatal("unarchive setting ignored")
	}
}

func TestExplainQueryPlans(t *testing.T) {
	st, err := New(filepath.Join(t.TempDir(), "eqp.db"), testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "whatsapp", "me", "Me")
	for i := 0; i < 20; i++ {
		cID, _ := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: fmt.Sprintf("r-%d", i), Title: fmt.Sprintf("Chat %d", i)})
		_, _ = st.DB.Exec(`UPDATE chats SET last_ts = ?, unread = ? WHERE id = ?`, int64(1700000000000+i), i%2, cID)
	}
	mailAcct, _ := st.UpsertAccount(ctx, "gmail", "me@example.com", "Mail")
	for i := 0; i < 60; i++ {
		flags := MailFlagSpam
		archived := 1
		switch i % 6 {
		case 0:
			flags = MailFlagInbox
			archived = 0
		case 1:
			flags = MailFlagSent
		case 2:
			flags = 0
		}
		_, _ = st.DB.Exec(`INSERT INTO chats (account_id, remote_id, kind, title, last_ts, archived, mail_flags) VALUES (?, ?, 'mail_thread', ?, ?, ?, ?)`,
			mailAcct, fmt.Sprintf("m-%d", i), fmt.Sprintf("Mail %d", i), int64(1700000000000+i), archived, flags)
	}
	_, _ = st.DB.Exec(`ANALYZE`)

	queries := map[string]string{
		"Inbox": `EXPLAIN QUERY PLAN
			SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
			WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000 AND c.archived = 0 AND c.kind != 'mail_thread' AND +c.low_priority = 0
			ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`,
		"Archive": `EXPLAIN QUERY PLAN
			SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
			WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
			  AND c.archived = 1
			  AND (c.mail_flags & 12) = 0
			ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`,
		"MailFolderSent": `EXPLAIN QUERY PLAN
			SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
			WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
			  AND c.kind = 'mail_thread' AND (c.mail_flags & 2) != 0
			ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`,
		"AccountChats": `EXPLAIN QUERY PLAN
			SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
			WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
			  AND c.archived = 0 AND c.account_id = 1
			ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`,
		"AccountMailFolder": `EXPLAIN QUERY PLAN
			SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
			WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
			  AND c.kind = 'mail_thread' AND c.account_id = 1 AND (c.mail_flags & 2) != 0
			ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`,
		"Unread1": `EXPLAIN QUERY PLAN SELECT COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id WHERE a.enabled = 1 AND c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1) AND c.kind != 'mail_thread' AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= 1900000000000`,
		"Unread2": `EXPLAIN QUERY PLAN SELECT COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id WHERE a.enabled = 1 AND c.archived = 0 AND c.kind = 'mail_thread' AND (c.unread > 0 OR c.marked_unread = 1)`,
		"Unread3": `EXPLAIN QUERY PLAN SELECT COUNT(*) FROM chats WHERE archived = 0 AND low_priority = 1 AND (unread > 0 OR marked_unread = 1)`,
		"Unread4": `EXPLAIN QUERY PLAN SELECT c.account_id, COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id WHERE a.enabled = 1 AND c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1) AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= 1900000000000 GROUP BY c.account_id`,
		"BadgeSummary": `EXPLAIN QUERY PLAN
			SELECT c.account_id,
			       SUM(CASE WHEN a.enabled = 1 AND c.kind != 'mail_thread' AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= 1900000000000 AND (0 = 0 OR COALESCE(c.space_override, a.space) = 'work') THEN 1 ELSE 0 END),
			       SUM(CASE WHEN a.enabled = 1 AND c.kind = 'mail_thread' THEN 1 ELSE 0 END),
			       SUM(CASE WHEN c.low_priority = 1 THEN 1 ELSE 0 END),
			       SUM(CASE WHEN a.enabled = 1 AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= 1900000000000 THEN 1 ELSE 0 END)
			FROM chats c
			LEFT JOIN accounts a ON a.id = c.account_id
			WHERE c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1)
			GROUP BY c.account_id`,
		"Recompute": `EXPLAIN QUERY PLAN SELECT COALESCE(SUM(CASE WHEN mm.labels LIKE '%"UNREAD"%' THEN 1 ELSE 0 END), 0), COALESCE(MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 1 ELSE 0 END), 0) FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = 1`,
	}
	for name, q := range queries {
		rows, err := st.DB.Query(q)
		if err != nil {
			t.Fatal(name, err)
		}
		var details []string
		for rows.Next() {
			var id, parent, notused int
			var detail string
			_ = rows.Scan(&id, &parent, &notused, &detail)
			details = append(details, detail)
		}
		rows.Close()
		joined := strings.Join(details, " | ")
		t.Logf("%s plan: %s", name, joined)
		for _, detail := range details {
			hasIndex := strings.Contains(detail, "USING INDEX") || strings.Contains(detail, "USING COVERING INDEX")
			if !hasIndex && (strings.Contains(detail, "SCAN c") || strings.Contains(detail, "SCAN m ") || strings.Contains(detail, "SCAN chats")) {
				t.Fatalf("%s fell back to full table scan: %s", name, joined)
			}
			if (name == "Inbox" || name == "Archive" || name == "MailFolderSent" || name == "AccountChats" || name == "AccountMailFolder") && strings.Contains(detail, "USE TEMP B-TREE FOR ORDER BY") {
				t.Fatalf("%s used temp B-tree for ORDER BY: %s", name, joined)
			}
			if (name == "Archive" || name == "MailFolderSent" || name == "AccountMailFolder") && strings.Contains(detail, "CORRELATED") {
				t.Fatalf("%s used a correlated subquery instead of mail_flags: %s", name, joined)
			}
		}
		if name == "Archive" && !strings.Contains(joined, "chats_archive_clean_idx") {
			t.Fatalf("Archive did not use chats_archive_clean_idx: %s", joined)
		}
		if name == "BadgeSummary" {
			if !strings.Contains(joined, "chats_unread_partial") {
				t.Fatalf("BadgeSummary did not use chats_unread_partial: %s", joined)
			}
			if strings.Contains(joined, "USE TEMP B-TREE FOR GROUP BY") {
				t.Fatalf("BadgeSummary used temp B-tree for GROUP BY: %s", joined)
			}
		}
	}
}

func TestPreviewOfHugeBody(t *testing.T) {
	ref := func(s string) string {
		p := strings.Join(strings.Fields(s), " ")
		if r := []rune(p); len(r) > 140 {
			p = string(r[:140]) + "…"
		}
		return p
	}
	cases := []string{
		"",
		"   \t\n  ",
		"  hello   world \n\t there  ",
		strings.Repeat("a", 140) + "   ",
		strings.Repeat("a", 140) + " b",
		strings.Repeat("é", 139) + " z",
		strings.Repeat("  word\n", 30000),
	}
	for i, tc := range cases {
		got := previewOf(Message{Kind: "text", Body: tc})
		want := ref(tc)
		if got != want {
			t.Fatalf("case %d: got %q, want %q", i, got, want)
		}
	}
}

func TestUpsertChatAndMigrationIndexes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mig.db")
	st, err := New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "gmail", "a@b.com", "A")
	id1, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "r1", Kind: "mail_thread", Title: "Hello"})
	if err != nil {
		t.Fatal(err)
	}
	id2, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "r1", Kind: "mail_thread", Title: "Hello"})
	if err != nil || id2 != id1 {
		t.Fatalf("idempotent upsert failed: %d vs %d, err=%v", id1, id2, err)
	}
	// Empty title preserves existing title.
	id3, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "r1", Kind: "mail_thread", Title: ""})
	if err != nil || id3 != id1 {
		t.Fatal(err)
	}
	c, _ := st.Chat(ctx, id1)
	if c.Title != "Hello" {
		t.Fatalf("title overwritten: %q", c.Title)
	}

	// Simulate an existing v2 DB with legacy indexes and missing v3 indexes.
	for _, idx := range []string{"chats_list_idx", "chats_unread_partial", "messages_chat_ts_id_idx"} {
		_, _ = st.DB.Exec(`DROP INDEX IF EXISTS ` + idx)
	}
	_, _ = st.DB.Exec(`CREATE INDEX IF NOT EXISTS chats_inbox ON chats (archived, last_ts DESC)`)
	_, _ = st.DB.Exec(`CREATE INDEX IF NOT EXISTS messages_timeline ON messages (chat_id, ts)`)
	_, _ = st.DB.Exec(`PRAGMA user_version = 2`)
	st.Close()

	st, err = New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	var ver int
	_ = st.DB.QueryRow(`PRAGMA user_version`).Scan(&ver)
	if want := 1 + len(migrations); ver != want {
		t.Fatalf("user_version = %d, want %d", ver, want)
	}
	var vpnTbl string
	if err := st.DB.QueryRow(`SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'vpn_tunnels'`).Scan(&vpnTbl); err != nil {
		t.Fatalf("missing vpn_tunnels table after migration: %v", err)
	}
	for _, idx := range []string{"chats_list_idx", "chats_unread_partial", "messages_chat_ts_id_idx"} {
		var name string
		if err := st.DB.QueryRow(`SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?`, idx).Scan(&name); err != nil {
			t.Fatalf("missing index %s after v3 migration: %v", idx, err)
		}
	}
	for _, legacy := range []string{"chats_inbox", "messages_timeline"} {
		var name string
		if err := st.DB.QueryRow(`SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?`, legacy).Scan(&name); err == nil {
			t.Fatalf("legacy index %s was not dropped during v3 migration", legacy)
		}
	}
}

func BenchmarkPreviewOfHugeBody(b *testing.B) {
	msg := Message{Kind: "email", Body: strings.Repeat("  hello\tworld\nthis is a long email body ", 5000)}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		_ = previewOf(msg)
	}
}

func TestClaimSyncLock(t *testing.T) {
	st, err := New(filepath.Join(t.TempDir(), "lock.db"), testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	id, err := st.UpsertAccount(ctx, "fanvue", "me", "Me")
	if err != nil {
		t.Fatal(err)
	}
	release, ok, err := st.ClaimSyncLock(ctx, id, "fanvue.refresh", time.Minute)
	if err != nil || !ok || release == nil {
		t.Fatalf("first claim ok=%v err=%v", ok, err)
	}
	_, ok, err = st.ClaimSyncLock(ctx, id, "fanvue.refresh", time.Minute)
	if err != nil || ok {
		t.Fatalf("second claim should be busy, ok=%v err=%v", ok, err)
	}
	release()
	release, ok, err = st.ClaimSyncLock(ctx, id, "fanvue.refresh", time.Minute)
	if err != nil || !ok {
		t.Fatalf("claim after release ok=%v err=%v", ok, err)
	}
	release()
	old := time.Now().Add(-2 * time.Minute).UnixMilli()
	if err := st.SetSyncState(ctx, id, "fanvue.refresh", fmt.Sprintf("%d", old)); err != nil {
		t.Fatal(err)
	}
	release, ok, err = st.ClaimSyncLock(ctx, id, "fanvue.refresh", time.Minute)
	if err != nil || !ok {
		t.Fatalf("stale lock should be takeable, ok=%v err=%v", ok, err)
	}
	release()
}

func BenchmarkUpsertChatExisting(b *testing.B) {
	st, err := New(filepath.Join(b.TempDir(), "u.db"), testKey())
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, _ := st.UpsertAccount(ctx, "fanvue", "me", "Me")
	info := ChatInfo{RemoteID: "fan-1", Kind: "dm", Title: "Fan One"}
	_, _ = st.UpsertChat(ctx, acct, info)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := st.UpsertChat(ctx, acct, info); err != nil {
			b.Fatal(err)
		}
	}
}

// v4: files with a caption were filed as text and never shown. They get their real kind back.
func TestMigrationBringsBackCaptionedFiles(t *testing.T) {
	path := filepath.Join(t.TempDir(), "m.db")
	key := bytes.Repeat([]byte{9}, 32)
	s, err := New(path, key)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acct, _ := s.UpsertAccount(ctx, "signal", "me", "")
	chat, _ := s.UpsertChat(ctx, acct, ChatInfo{RemoteID: "c"})
	want := map[int64]string{}
	for i, mt := range []string{"video/mp4", "image/jpeg", "application/pdf", "image/gif", "audio/mp4", ""} {
		id, _, err := s.InsertMessage(ctx, Message{ChatID: chat, IsFromMe: true, TS: int64(i + 1), Kind: "text", Body: "caption"})
		if err != nil {
			t.Fatal(err)
		}
		want[id] = []string{"video", "image", "file", "gif", "audio", "text"}[i]
		if mt != "" {
			if _, err := s.DB.Exec(`INSERT INTO attachments (message_id, mime, name) VALUES (?, ?, 'f')`, id, mt); err != nil {
				t.Fatal(err)
			}
		}
	}
	if _, err := s.DB.Exec(`PRAGMA user_version = 3`); err != nil {
		t.Fatal(err)
	}
	s.Close()
	if s, err = New(path, key); err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	for id, kind := range want {
		if m, err := s.Message(ctx, id); err != nil || m.Kind != kind || m.Body != "caption" {
			t.Errorf("message %d is %q, want %q (%v)", id, m.Kind, kind, err)
		}
	}
}

// The number of a message that was taken back is never given out again, not even after a restart.
func TestRemovedNumbersAreNotReused(t *testing.T) {
	path, key := filepath.Join(t.TempDir(), "n.db"), bytes.Repeat([]byte{8}, 32)
	s, err := New(path, key)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acct, _ := s.UpsertAccount(ctx, "signal", "me", "")
	chat, _ := s.UpsertChat(ctx, acct, ChatInfo{RemoteID: "c"})
	add := func() int64 {
		id, ok, err := s.InsertMessage(ctx, Message{ChatID: chat, IsFromMe: true, TS: 1, Body: "x"})
		if err != nil || !ok {
			t.Fatal(ok, err)
		}
		return id
	}
	a, b := add(), add()
	if err := s.DeleteUnsent(ctx, b); err != nil {
		t.Fatal(err)
	}
	s.Close()
	if s, err = New(path, key); err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	c, d := add(), add()
	if a != 1 || b != 2 || c != 3 || d != 4 {
		t.Fatalf("numbers %d %d %d %d, want 1 2 3 4", a, b, c, d)
	}
	_ = s.DeleteUnsent(ctx, a) // an older one must not hold newer numbers back
	if e := add(); e != 5 {
		t.Fatalf("got %d, want %d", e, 5)
	}
}

func TestMailFlagsMigrationAndTriggers(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mailflags.db")
	st, err := New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "gmail", "me@example.com", "Me")
	if err != nil {
		t.Fatal(err)
	}
	chat, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "thr-1", Kind: "mail_thread", Title: "Project"})
	if err != nil {
		t.Fatal(err)
	}
	m1, _, err := st.InsertMessage(ctx, Message{ChatID: chat, RemoteID: "m1", TS: 100, Kind: "email", Body: "hello"})
	if err != nil {
		t.Fatal(err)
	}
	m2, _, err := st.InsertMessage(ctx, Message{ChatID: chat, RemoteID: "m2", TS: 200, Kind: "email", Body: "reply"})
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutMailMeta(ctx, m1, MailMeta{Subject: "Project", Labels: []string{"INBOX", "UNREAD"}}); err != nil {
		t.Fatal(err)
	}
	if err := st.PutMailMeta(ctx, m2, MailMeta{Subject: "Project", Labels: []string{"SENT", "SPAM"}}); err != nil {
		t.Fatal(err)
	}
	getFlags := func(cid int64) int {
		var f int
		if err := st.DB.QueryRow(`SELECT mail_flags FROM chats WHERE id = ?`, cid).Scan(&f); err != nil {
			t.Fatal(err)
		}
		return f
	}
	want := MailFlagInbox | MailFlagSent | MailFlagSpam
	if got := getFlags(chat); got != want {
		t.Fatalf("after insert mail_flags = %d, want %d", got, want)
	}

	// Non-folder label toggle (UNREAD -> STARRED) keeps mail_flags untouched without rescanning.
	if err := st.SetMailLabels(ctx, m1, []string{"INBOX", "STARRED"}); err != nil {
		t.Fatal(err)
	}
	if got := getFlags(chat); got != want {
		t.Fatalf("after non-folder label update mail_flags = %d, want %d", got, want)
	}

	// Pure folder-bit addition triggers O(1) mail_meta_au_add.
	if err := st.SetMailLabels(ctx, m1, []string{"INBOX", "STARRED", "DRAFT"}); err != nil {
		t.Fatal(err)
	}
	want = MailFlagInbox | MailFlagDraft | MailFlagSent | MailFlagSpam
	if got := getFlags(chat); got != want {
		t.Fatalf("after pure add mail_flags = %d, want %d", got, want)
	}

	// Updating labels clears SPAM and adds TRASH via mail_meta_au_remove.
	if err := st.SetMailLabels(ctx, m2, []string{"SENT", "TRASH"}); err != nil {
		t.Fatal(err)
	}
	want = MailFlagInbox | MailFlagDraft | MailFlagSent | MailFlagTrash
	if got := getFlags(chat); got != want {
		t.Fatalf("after update mail_flags = %d, want %d", got, want)
	}

	// Deleting message m2 cascades to mail_meta and clears SENT | TRASH via messages_ad_mail trigger.
	if _, err := st.DB.Exec(`DELETE FROM messages WHERE id = ?`, m2); err != nil {
		t.Fatal(err)
	}
	if got := getFlags(chat); got != MailFlagInbox|MailFlagDraft {
		t.Fatalf("after message delete mail_flags = %d, want %d", got, MailFlagInbox|MailFlagDraft)
	}

	// RecomputeMailThread stays consistent with mail_flags, unread, and archived.
	if err := st.SetMailLabels(ctx, m1, []string{"DRAFT"}); err != nil {
		t.Fatal(err)
	}
	if err := st.RecomputeMailThread(ctx, chat); err != nil {
		t.Fatal(err)
	}
	var unread, archived, flags int
	if err := st.DB.QueryRow(`SELECT unread, archived, mail_flags FROM chats WHERE id = ?`, chat).Scan(&unread, &archived, &flags); err != nil {
		t.Fatal(err)
	}
	if unread != 0 || archived != 1 || flags != MailFlagDraft {
		t.Fatalf("recompute got unread=%d archived=%d flags=%d, want 0 1 %d", unread, archived, flags, MailFlagDraft)
	}

	// Reopening an already-migrated v6 DB skips schemaSQL cleanly and preserves data & triggers.
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st, err = New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if got := getFlags(chat); got != MailFlagDraft {
		t.Fatalf("after reopen mail_flags = %d, want %d", got, MailFlagDraft)
	}

	// UpsertChat changing an existing chat's kind into mail_thread must recompute mail_flags.
	dmChat, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "promoted", Kind: "dm", Title: "Promoted"})
	if err != nil {
		t.Fatal(err)
	}
	pm, _, err := st.InsertMessage(ctx, Message{ChatID: dmChat, RemoteID: "pm1", TS: 10, Kind: "email", Body: "hi"})
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutMailMeta(ctx, pm, MailMeta{Labels: []string{"SENT"}}); err != nil {
		t.Fatal(err)
	}
	if got := getFlags(dmChat); got != 0 {
		t.Fatalf("non-mail chat mail_flags = %d, want 0", got)
	}
	if _, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "promoted", Kind: "mail_thread", Title: "Promoted"}); err != nil {
		t.Fatal(err)
	}
	if got := getFlags(dmChat); got != MailFlagSent {
		t.Fatalf("after kind->mail_thread mail_flags = %d, want %d", got, MailFlagSent)
	}
	// Transitioning back out of mail_thread must clear mail_flags so non-mail chats always keep mail_flags = 0.
	if _, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "promoted", Kind: "dm", Title: "Promoted"}); err != nil {
		t.Fatal(err)
	}
	if got := getFlags(dmChat); got != 0 {
		t.Fatalf("after kind->dm mail_flags = %d, want 0", got)
	}
}

func TestMigrationV5ToV6BackfillMatchesLabelQueries(t *testing.T) {
	path := filepath.Join(t.TempDir(), "legacy-v5.db")
	rawDB, err := Open(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	// Construct an authentic pre-v6 database: schemaSQL + v2..v5 migrations only (no mail_flags column).
	if _, err := rawDB.Exec(schemaSQL); err != nil {
		rawDB.Close()
		t.Fatal(err)
	}
	for i := 0; i < 4; i++ {
		if _, err := rawDB.Exec(migrations[i]); err != nil {
			rawDB.Close()
			t.Fatalf("pre-v6 migration %d: %v", i+2, err)
		}
	}
	if _, err := rawDB.Exec(`PRAGMA user_version = 5`); err != nil {
		rawDB.Close()
		t.Fatal(err)
	}

	// Verify mail_flags does not exist before upgrade.
	rows, err := rawDB.Query(`PRAGMA table_info(chats)`)
	if err != nil {
		rawDB.Close()
		t.Fatal(err)
	}
	for rows.Next() {
		var cid, notnull, pk int
		var name, ctype string
		var dflt any
		_ = rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk)
		if name == "mail_flags" {
			rows.Close()
			rawDB.Close()
			t.Fatal("pre-v6 DB unexpectedly already has mail_flags")
		}
	}
	rows.Close()

	// Seed accounts, DMs, and mail threads covering every label combination before v6 runs.
	res, err := rawDB.Exec(`INSERT INTO accounts (network, remote_id, display_name, created_at) VALUES ('gmail', 'me@example.com', 'Me', 1)`)
	if err != nil {
		rawDB.Close()
		t.Fatal(err)
	}
	acctID, _ := res.LastInsertId()

	type seedChat struct {
		remote    string
		kind      string
		archived  int
		ts        int64
		msgLabels []string // one email message per entry; nil = no mail_meta
		wantFlags int
	}
	seeds := []seedChat{
		{remote: "dm-arch", kind: "dm", archived: 1, ts: 100, msgLabels: nil, wantFlags: 0},
		{remote: "dm-live", kind: "dm", archived: 0, ts: 101, msgLabels: nil, wantFlags: 0},
		{remote: "mail-inbox", kind: "mail_thread", archived: 0, ts: 102, msgLabels: []string{`["INBOX","UNREAD"]`}, wantFlags: MailFlagInbox},
		{remote: "mail-sent-inbox", kind: "mail_thread", archived: 0, ts: 103, msgLabels: []string{`["INBOX"]`, `["SENT"]`}, wantFlags: MailFlagInbox | MailFlagSent},
		{remote: "mail-draft", kind: "mail_thread", archived: 1, ts: 104, msgLabels: []string{`["DRAFT"]`}, wantFlags: MailFlagDraft},
		{remote: "mail-spam", kind: "mail_thread", archived: 1, ts: 105, msgLabels: []string{`["SPAM"]`}, wantFlags: MailFlagSpam},
		{remote: "mail-trash-mix", kind: "mail_thread", archived: 1, ts: 106, msgLabels: []string{`["SENT"]`, `["TRASH"]`}, wantFlags: MailFlagSent | MailFlagTrash},
		{remote: "mail-clean-arch", kind: "mail_thread", archived: 1, ts: 107, msgLabels: []string{`["CATEGORY_UPDATES"]`}, wantFlags: 0},
		{remote: "mail-no-meta", kind: "mail_thread", archived: 1, ts: 108, msgLabels: nil, wantFlags: 0},
	}
	wantByID := map[int64]int{}
	for idx, s := range seeds {
		cres, err := rawDB.Exec(`INSERT INTO chats (account_id, remote_id, kind, title, last_ts, archived) VALUES (?, ?, ?, ?, ?, ?)`,
			acctID, s.remote, s.kind, s.remote, s.ts, s.archived)
		if err != nil {
			rawDB.Close()
			t.Fatal(err)
		}
		cid, _ := cres.LastInsertId()
		wantByID[cid] = s.wantFlags
		for j, lbl := range s.msgLabels {
			mres, err := rawDB.Exec(`INSERT INTO messages (chat_id, remote_id, ts, kind, body) VALUES (?, ?, ?, 'email', 'body')`,
				cid, fmt.Sprintf("m-%d-%d", idx, j), s.ts+int64(j))
			if err != nil {
				rawDB.Close()
				t.Fatal(err)
			}
			mid, _ := mres.LastInsertId()
			if _, err := rawDB.Exec(`INSERT INTO mail_meta (message_id, labels) VALUES (?, ?)`, mid, lbl); err != nil {
				rawDB.Close()
				t.Fatal(err)
			}
		}
	}
	if err := rawDB.Close(); err != nil {
		t.Fatal(err)
	}

	// Reopen via store.New to execute the production v5 -> v6 migration and backfill.
	st, err := New(path, testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	var uv int
	wantVer := len(migrations) + 1
	if err := st.DB.QueryRow(`PRAGMA user_version`).Scan(&uv); err != nil || uv != wantVer {
		t.Fatalf("post-migration user_version = %d (err=%v), want %d", uv, err, wantVer)
	}
	for cid, want := range wantByID {
		var got int
		if err := st.DB.QueryRow(`SELECT mail_flags FROM chats WHERE id = ?`, cid).Scan(&got); err != nil {
			t.Fatal(err)
		}
		if got != want {
			t.Fatalf("chat %d backfilled mail_flags = %d, want %d", cid, got, want)
		}
	}

	// Verify exact ordered ID parity between legacy EXISTS+LIKE queries and new mail_flags queries across all folders.
	queryIDs := func(q string) []int64 {
		t.Helper()
		r, err := st.DB.Query(q)
		if err != nil {
			t.Fatalf("query failed: %v\n%s", err, q)
		}
		defer r.Close()
		var out []int64
		for r.Next() {
			var id int64
			if err := r.Scan(&id); err != nil {
				t.Fatal(err)
			}
			out = append(out, id)
		}
		return out
	}
	const orderClause = ` ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC`
	pairs := []struct {
		name   string
		legacy string
		fast   string
	}{
		{
			name:   "Archive",
			legacy: `SELECT c.id FROM chats c WHERE c.archived = 1 AND (c.kind != 'mail_thread' OR NOT EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND (mm.labels LIKE '%"SPAM"%' OR mm.labels LIKE '%"TRASH"%')))` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.archived = 1 AND (c.mail_flags & 12) = 0` + orderClause,
		},
		{
			name:   "MailArchive",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND c.archived = 1 AND NOT EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND (mm.labels LIKE '%"SPAM"%' OR mm.labels LIKE '%"TRASH"%'))` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND c.archived = 1 AND (c.mail_flags & 12) = 0` + orderClause,
		},
		{
			name:   "Draft",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"DRAFT"%')` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND (c.mail_flags & 1) != 0` + orderClause,
		},
		{
			name:   "Sent",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"SENT"%')` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND (c.mail_flags & 2) != 0` + orderClause,
		},
		{
			name:   "Spam",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"SPAM"%')` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND (c.mail_flags & 4) != 0` + orderClause,
		},
		{
			name:   "Trash",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"TRASH"%')` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND (c.mail_flags & 8) != 0` + orderClause,
		},
		{
			name:   "Inbox",
			legacy: `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"INBOX"%')` + orderClause,
			fast:   `SELECT c.id FROM chats c WHERE c.kind = 'mail_thread' AND (c.mail_flags & 16) != 0` + orderClause,
		},
	}
	for _, p := range pairs {
		gotOld := queryIDs(p.legacy)
		gotNew := queryIDs(p.fast)
		if len(gotNew) == 0 || !reflect.DeepEqual(gotOld, gotNew) {
			t.Fatalf("%s parity mismatch: legacy=%v fast=%v", p.name, gotOld, gotNew)
		}
	}
}

func BenchmarkMailQueries_OldExistsVsMailFlags(b *testing.B) {
	st, err := New(filepath.Join(b.TempDir(), "bench.db"), testKey())
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "gmail", "me@example.com", "Me")
	if err != nil {
		b.Fatal(err)
	}
	tx, err := st.DB.Begin()
	if err != nil {
		b.Fatal(err)
	}
	// Populate 5,000 mail threads (6 messages each = 30,000 email messages) plus 150 older archived DM chats.
	for i := 0; i < 150; i++ {
		if _, err := tx.Exec(`INSERT INTO chats (account_id, remote_id, kind, title, last_ts, archived, mail_flags) VALUES (?, ?, 'dm', ?, ?, 1, 0)`,
			acct, fmt.Sprintf("dm-%d", i), fmt.Sprintf("DM %d", i), int64(1700000000000+i*10)); err != nil {
			b.Fatal(err)
		}
	}
	for i := 0; i < 5000; i++ {
		archived := 1
		labels := `["SPAM"]`
		flags := MailFlagSpam
		switch i % 10 {
		case 0:
			archived = 0
			labels = `["INBOX"]`
			flags = MailFlagInbox
		case 1:
			labels = `["TRASH"]`
			flags = MailFlagTrash
		case 2:
			labels = `["SENT"]`
			flags = MailFlagSent
		case 9:
			labels = `["CATEGORY_UPDATES"]`
			flags = 0
		}
		res, err := tx.Exec(`INSERT INTO chats (account_id, remote_id, kind, title, last_ts, archived, mail_flags) VALUES (?, ?, 'mail_thread', ?, ?, ?, ?)`,
			acct, fmt.Sprintf("t-%d", i), fmt.Sprintf("Thread %d", i), int64(1700000000000+i), archived, flags)
		if err != nil {
			b.Fatal(err)
		}
		cid, _ := res.LastInsertId()
		for j := 0; j < 6; j++ {
			mres, err := tx.Exec(`INSERT INTO messages (chat_id, remote_id, ts, kind, body) VALUES (?, ?, ?, 'email', 'hello')`,
				cid, fmt.Sprintf("m-%d-%d", i, j), int64(1700000000000+i+j))
			if err != nil {
				b.Fatal(err)
			}
			mid, _ := mres.LastInsertId()
			if _, err := tx.Exec(`INSERT INTO mail_meta (message_id, labels) VALUES (?, ?)`, mid, labels); err != nil {
				b.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		b.Fatal(err)
	}
	_, _ = st.DB.Exec(`ANALYZE`)

	oldArchiveSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.archived = 1
		  AND (c.kind != 'mail_thread' OR NOT EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND (mm.labels LIKE '%"SPAM"%' OR mm.labels LIKE '%"TRASH"%')))
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`
	newArchiveSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.archived = 1
		  AND (c.mail_flags & 12) = 0
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`
	oldMailArchiveSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.kind = 'mail_thread' AND c.archived = 1
		  AND NOT EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND (mm.labels LIKE '%"SPAM"%' OR mm.labels LIKE '%"TRASH"%'))
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`
	newMailArchiveSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.kind = 'mail_thread' AND c.archived = 1 AND (c.mail_flags & 12) = 0
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`
	oldSentSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.kind = 'mail_thread' AND EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%"SENT"%')
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`
	newSentSQL := `SELECT c.id FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
		WHERE a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= 1900000000000
		  AND c.kind = 'mail_thread' AND (c.mail_flags & 2) != 0
		ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC LIMIT 200`

	runCount := func(q string) int {
		rows, err := st.DB.Query(q)
		if err != nil {
			b.Fatal(err)
		}
		defer rows.Close()
		n := 0
		for rows.Next() {
			var id int64
			_ = rows.Scan(&id)
			n++
		}
		return n
	}
	// Sanity-check that both queries return the exact same row counts.
	if a, c := runCount(oldArchiveSQL), runCount(newArchiveSQL); a != c || a == 0 {
		b.Fatalf("archive mismatch old=%d new=%d", a, c)
	}
	if a, c := runCount(oldMailArchiveSQL), runCount(newMailArchiveSQL); a != c || a == 0 {
		b.Fatalf("mail archive mismatch old=%d new=%d", a, c)
	}
	if a, c := runCount(oldSentSQL), runCount(newSentSQL); a != c || a == 0 {
		b.Fatalf("sent mismatch old=%d new=%d", a, c)
	}

	run := func(name, q string) {
		b.Run(name, func(b *testing.B) {
			for i := 0; i < b.N; i++ {
				_ = runCount(q)
			}
		})
	}
	run("Archive_NewMailFlags", newArchiveSQL)
	run("MailArchive_NewMailFlags", newMailArchiveSQL)
	run("Sent_NewMailFlags", newSentSQL)
	// The old queries get the old library: without the new indexes, and with fresh planner statistics.
	dropSpeedIndexes(b, st)
	if _, err := st.DB.Exec(`ANALYZE`); err != nil {
		b.Fatal(err)
	}
	run("Archive_OldExists", oldArchiveSQL)
	run("MailArchive_OldExists", oldMailArchiveSQL)
	run("Sent_OldExists", oldSentSQL)
}

func BenchmarkMigrationV6Cost(b *testing.B) {
	// Measure the one-time v5 -> v6 backfill + index build cost on a 3,000-thread / 6,000-message DB.
	st, err := New(filepath.Join(b.TempDir(), "migbench.db"), testKey())
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "gmail", "me@example.com", "Me")
	if err != nil {
		b.Fatal(err)
	}
	tx, err := st.DB.Begin()
	if err != nil {
		b.Fatal(err)
	}
	for i := 0; i < 3000; i++ {
		labels := `["INBOX"]`
		if i%3 == 0 {
			labels = `["SENT"]`
		} else if i%3 == 1 {
			labels = `["SPAM"]`
		}
		res, err := tx.Exec(`INSERT INTO chats (account_id, remote_id, kind, title, last_ts, archived) VALUES (?, ?, 'mail_thread', ?, ?, 1)`,
			acct, fmt.Sprintf("m-%d", i), fmt.Sprintf("Thread %d", i), int64(1700000000000+i))
		if err != nil {
			b.Fatal(err)
		}
		cid, _ := res.LastInsertId()
		for j := 0; j < 2; j++ {
			mres, err := tx.Exec(`INSERT INTO messages (chat_id, remote_id, ts, kind, body) VALUES (?, ?, ?, 'email', 'hello')`,
				cid, fmt.Sprintf("mm-%d-%d", i, j), int64(1700000000000+i+j))
			if err != nil {
				b.Fatal(err)
			}
			mid, _ := mres.LastInsertId()
			if _, err := tx.Exec(`INSERT INTO mail_meta (message_id, labels) VALUES (?, ?)`, mid, labels); err != nil {
				b.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		b.Fatal(err)
	}

	// Compares what store.New previously executed on every warm open (schemaSQL + PRAGMA optimize)
	// against the new version-gated fast path (PRAGMA user_version check only).
	b.Run("WarmOpen_LegacySchemaAndOptimize", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			if _, err := st.DB.Exec(schemaSQL); err != nil {
				b.Fatal(err)
			}
			if _, err := st.DB.Exec(`PRAGMA optimize`); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("WarmOpen_NewVersionCheckOnly", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			var v int
			if err := st.DB.QueryRow(`PRAGMA user_version`).Scan(&v); err != nil {
				b.Fatal(err)
			}
		}
	})
}

// The one-time upgrade as an older library really goes through it: no new indexes or triggers yet, in a library
// with 3,000 mail threads among 100,000 messages.
func BenchmarkUpgradeRealSize(b *testing.B) {
	path := filepath.Join(b.TempDir(), "upgrade.db")
	st, err := New(path, testKey())
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	acct, _ := fillThreads(b, st, 3000)
	chat, err := st.UpsertChat(context.Background(), acct, ChatInfo{RemoteID: "big", Kind: "dm", Title: "Big chat"})
	if err != nil {
		b.Fatal(err)
	}
	if _, err := st.DB.Exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 97000)
		INSERT INTO messages (chat_id, remote_id, ts, kind, body) SELECT ?, 'dm-' || i, 1700000000000 + i, 'text',
		'an ordinary message of about the usual length, number ' || i FROM n`, chat); err != nil {
		b.Fatal(err)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		b.StopTimer()
		dropSpeedIndexes(b, st)
		for _, t := range []string{"mail_meta_ai", "mail_meta_au_add", "mail_meta_au_remove", "mail_meta_ad", "messages_ad_mail"} {
			if _, err := st.DB.Exec(`DROP TRIGGER ` + t); err != nil {
				b.Fatal(err)
			}
		}
		if _, err := st.DB.Exec(`UPDATE chats SET mail_flags = 0; PRAGMA user_version = 5`); err != nil {
			b.Fatal(err)
		}
		b.StartTimer()
		if _, err := migrate(st.DB); err != nil {
			b.Fatal(err)
		}
	}
	b.StopTimer()
	if fi, err := os.Stat(path); err == nil {
		b.ReportMetric(float64(fi.Size())/(1<<20), "MB-library")
	}
}

func BenchmarkMailWriteTriggers(b *testing.B) {
	// Measure write-side cost of v6 mail_flags triggers on a 20-message thread.
	st, err := New(filepath.Join(b.TempDir(), "writebench.db"), testKey())
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "gmail", "me@example.com", "Me")
	if err != nil {
		b.Fatal(err)
	}
	chat, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "big-thread", Kind: "mail_thread", Title: "Big Thread"})
	if err != nil {
		b.Fatal(err)
	}
	var targetMsg int64
	for i := 0; i < 20; i++ {
		mid, _, err := st.InsertMessage(ctx, Message{
			ChatID: chat, RemoteID: fmt.Sprintf("seed-%d", i), TS: int64(1700000000000 + i), Kind: "email", Body: "body",
		})
		if err != nil {
			b.Fatal(err)
		}
		if err := st.PutMailMeta(ctx, mid, MailMeta{Labels: []string{"INBOX"}}); err != nil {
			b.Fatal(err)
		}
		targetMsg = mid
	}

	insertChat, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: "insert-thread", Kind: "mail_thread", Title: "Insert Thread"})
	if err != nil {
		b.Fatal(err)
	}
	var seq int64
	b.Run("PutMailMeta_WithTriggers", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			b.StopTimer()
			seq++
			mid, _, err := st.InsertMessage(ctx, Message{
				ChatID: insertChat, RemoteID: fmt.Sprintf("ins-%d", seq), TS: int64(1700000100000 + seq), Kind: "email", Body: "body",
			})
			if err != nil {
				b.Fatal(err)
			}
			b.StartTimer()
			if err := st.PutMailMeta(ctx, mid, MailMeta{Labels: []string{"SENT"}}); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("SetMailLabels_UnreadToggle_WithTriggers_20MsgThread", func(b *testing.B) {
		// Most common Gmail label write (marking read/unread): non-folder bits unchanged -> triggers skip completely.
		for i := 0; i < b.N; i++ {
			lbl := []string{"INBOX"}
			if i%2 == 0 {
				lbl = []string{"INBOX", "UNREAD"}
			}
			if err := st.SetMailLabels(ctx, targetMsg, lbl); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("SetMailLabels_AddAndRemoveFlag_WithTriggers_20MsgThread", func(b *testing.B) {
		// Adding a flag bit is O(1) via mail_meta_au_add; removing a flag bit recomputes via mail_meta_au_remove.
		for i := 0; i < b.N; i++ {
			lbl := []string{"INBOX"}
			if i%2 == 0 {
				lbl = []string{"INBOX", "SENT"}
			}
			if err := st.SetMailLabels(ctx, targetMsg, lbl); err != nil {
				b.Fatal(err)
			}
		}
	})
	// Drop update triggers to measure pure baseline without trigger maintenance.
	if _, err := st.DB.Exec(`DROP TRIGGER IF EXISTS mail_meta_au_add; DROP TRIGGER IF EXISTS mail_meta_au_remove;`); err != nil {
		b.Fatal(err)
	}
	b.Run("SetMailLabels_NoTriggers_20MsgThread", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			lbl := []string{"INBOX"}
			if i%2 == 0 {
				lbl = []string{"INBOX", "UNREAD"}
			}
			if err := st.SetMailLabels(ctx, targetMsg, lbl); err != nil {
				b.Fatal(err)
			}
		}
	})
}

func BenchmarkParallelSQLCipherOpen(b *testing.B) {
	// Measure sequential vs parallel open of two SQLCipher databases (frequency.db + state.db in main.go).
	dir := b.TempDir()
	p1 := filepath.Join(dir, "frequency.db")
	p2 := filepath.Join(dir, "state.db")
	key := testKey()
	st1, err := New(p1, key)
	if err != nil {
		b.Fatal(err)
	}
	st1.Close()
	db2, err := Open(p2, key)
	if err != nil {
		b.Fatal(err)
	}
	db2.Close()

	b.Run("Sequential_TwoEncryptedDBs", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			s1, err := New(p1, key)
			if err != nil {
				b.Fatal(err)
			}
			d2, err := Open(p2, key)
			if err != nil {
				s1.Close()
				b.Fatal(err)
			}
			s1.Close()
			d2.Close()
		}
	})
	b.Run("Parallel_TwoEncryptedDBs", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			var wg sync.WaitGroup
			var s1 *Store
			var d2 *sql.DB
			var e1, e2 error
			wg.Add(2)
			go func() { defer wg.Done(); s1, e1 = New(p1, key) }()
			go func() { defer wg.Done(); d2, e2 = Open(p2, key) }()
			wg.Wait()
			if e1 != nil || e2 != nil {
				if s1 != nil {
					s1.Close()
				}
				if d2 != nil {
					d2.Close()
				}
				b.Fatalf("parallel open failed: %v %v", e1, e2)
			}
			s1.Close()
			d2.Close()
		}
	})
}

var speedIndexes = []string{
	"chats_account_list_idx", "chats_mail_list_idx", "chats_account_mail_idx", "chats_archive_clean_idx", "chats_mail_archive_idx",
	"chats_mail_draft_idx", "chats_mail_sent_idx", "chats_mail_spam_idx", "chats_mail_trash_idx",
}

func dropSpeedIndexes(tb testing.TB, st *Store) {
	tb.Helper()
	for _, n := range speedIndexes {
		if _, err := st.DB.Exec(`DROP INDEX ` + n); err != nil { // no IF EXISTS: a renamed index must fail here
			tb.Fatal(err)
		}
	}
}

func fillThreads(tb testing.TB, st *Store, n int) (acct int64, chats []int64) {
	tb.Helper()
	ctx := context.Background()
	acct, err := st.UpsertAccount(ctx, "gmail", "me@example.com", "Me")
	if err != nil {
		tb.Fatal(err)
	}
	labels := [][]string{{"INBOX"}, {"SENT"}, {"CATEGORY_UPDATES"}, {"TRASH"}, {"SPAM"}}
	for i := 0; i < n; i++ {
		id, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: fmt.Sprintf("t-%d", i), Kind: "mail_thread", Title: fmt.Sprintf("Thread %d", i)})
		if err != nil {
			tb.Fatal(err)
		}
		mid, _, err := st.InsertMessage(ctx, Message{ChatID: id, RemoteID: fmt.Sprintf("m-%d", i), TS: int64(1700000000000 + i), Kind: "email", Body: "hello"})
		if err != nil {
			tb.Fatal(err)
		}
		if err := st.PutMailMeta(ctx, mid, MailMeta{Labels: labels[i%len(labels)]}); err != nil {
			tb.Fatal(err)
		}
		if err := st.RecomputeMailThread(ctx, id); err != nil {
			tb.Fatal(err)
		}
		chats = append(chats, id)
	}
	return acct, chats
}

// What the extra indexes cost on writes: a new mail thread, and a new message in a thread already there.
func BenchmarkIndexWriteCost(b *testing.B) {
	for _, with := range []bool{false, true} {
		name := "WithoutNewIndexes"
		if with {
			name = "WithNewIndexes"
		}
		st, err := New(filepath.Join(b.TempDir(), "cost.db"), testKey())
		if err != nil {
			b.Fatal(err)
		}
		defer st.Close()
		ctx := context.Background()
		acct, chats := fillThreads(b, st, 1000)
		if !with {
			dropSpeedIndexes(b, st)
		}
		seq := 0
		b.Run("NewThread_"+name, func(b *testing.B) {
			for i := 0; i < b.N; i++ {
				seq++
				if _, err := st.UpsertChat(ctx, acct, ChatInfo{RemoteID: fmt.Sprintf("n-%d", seq), Kind: "mail_thread", Title: "New"}); err != nil {
					b.Fatal(err)
				}
			}
		})
		b.Run("NewMessage_"+name, func(b *testing.B) {
			for i := 0; i < b.N; i++ {
				seq++
				if _, _, err := st.InsertMessage(ctx, Message{ChatID: chats[seq%len(chats)], RemoteID: fmt.Sprintf("x-%d", seq), TS: int64(1800000000000 + seq), Kind: "email", Body: "hi"}); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

// How much room the extra indexes take for 3,000 mail threads.
func TestSpeedIndexesStaySmall(t *testing.T) {
	st, err := New(filepath.Join(t.TempDir(), "size.db"), testKey())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	fillThreads(t, st, 3000)
	used := func() (n int64) {
		var pages, free, size int64
		for q, dst := range map[string]*int64{"page_count": &pages, "freelist_count": &free, "page_size": &size} {
			if err := st.DB.QueryRow(`PRAGMA ` + q).Scan(dst); err != nil {
				t.Fatal(err)
			}
		}
		return (pages - free) * size
	}
	before := used()
	dropSpeedIndexes(t, st)
	cost := before - used()
	t.Logf("SIZE new indexes for 3,000 mail threads: %d KB", cost/1024)
	if cost <= 0 || cost > 2<<20 {
		t.Fatalf("new indexes take %d bytes, expected more than 0 and under 2 MB", cost)
	}
}

func TestSqliteDSNAndRedaction(t *testing.T) {
	dsn, err := sqliteDSN("/tmp/a+b%c?d#e f.db", [2]string{"hexkey", "deadbeef"}, [2]string{"mode", "ro"})
	if err != nil {
		t.Fatalf("plain path: %v", err)
	}
	if !strings.HasPrefix(dsn, "file:/tmp/a+b%25c%3fd%23e f.db?") {
		t.Fatalf("unexpected base in dsn: %s", dsn)
	}
	if !strings.Contains(dsn, "hexkey=deadbeef") || !strings.Contains(dsn, "mode=ro") {
		t.Fatalf("missing params in dsn: %s", dsn)
	}

	merged, err := sqliteDSN("file:/tmp/x.db?cache=shared&mode=rw#frag", [2]string{"mode", "ro"})
	if err != nil {
		t.Fatalf("file URI merge: %v", err)
	}
	if strings.Contains(merged, "#frag") || !strings.Contains(merged, "cache=shared") || !strings.Contains(merged, "mode=ro") {
		t.Fatalf("unexpected merged dsn: %s", merged)
	}

	upperMerged, err := sqliteDSN("FILE:/tmp/x.db?cache=shared&mode=rw&hexkey=stale#frag", [2]string{"hexkey", "deadbeef"}, [2]string{"mode", "ro"})
	if err != nil {
		t.Fatalf("uppercase FILE URI merge: %v", err)
	}
	if strings.Contains(upperMerged, "#frag") || !strings.HasPrefix(upperMerged, "file:/tmp/x.db?") || !strings.Contains(upperMerged, "hexkey=deadbeef") || strings.Contains(upperMerged, "stale") || !strings.Contains(upperMerged, "mode=ro") {
		t.Fatalf("unexpected uppercase merged dsn: %s", upperMerged)
	}

	bare, err := sqliteDSN("file:/tmp/x.db")
	if err != nil || bare != "file:/tmp/x.db" {
		t.Fatalf("bare file URI: got %q, err=%v", bare, err)
	}

	secret := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	_, err = sqliteDSN("file:/tmp/x.db?hexkey="+secret+"&bad=%ZZ", [2]string{"mode", "ro"})
	if err == nil {
		t.Fatal("expected error for invalid percent-encoding in URI query")
	}
	if strings.Contains(err.Error(), secret) {
		t.Fatalf("sqliteDSN error leaked secret key: %v", err)
	}
	for _, uri := range []string{"file:/nonexistent/path/x.db?hexkey=" + secret, "FILE:/nonexistent/path/x.db?hexkey=" + secret} {
		if _, err := Open(uri, testKey()); err == nil {
			t.Fatalf("expected Open on nonexistent %s to fail", redactDSNPath(uri))
		} else if strings.Contains(err.Error(), secret) {
			t.Fatalf("Open error leaked secret key: %v", err)
		}
		if _, err := OpenReadOnly(uri, testKey()); err == nil {
			t.Fatalf("expected OpenReadOnly on nonexistent %s to fail", redactDSNPath(uri))
		} else if strings.Contains(err.Error(), secret) {
			t.Fatalf("OpenReadOnly error leaked secret key: %v", err)
		}
	}

	// End-to-end Open + OpenReadOnly round-trip on a filesystem path containing +, %, ?, #, and space,
	// and with an uppercase FILE: URI normalized to lowercase for SQLite's URI parser.
	specialPath := filepath.Join(t.TempDir(), "a+b%c?d#e f.db")
	rw, err := Open(specialPath, testKey())
	if err != nil {
		t.Fatalf("Open special path: %v", err)
	}
	if _, err := rw.Exec(`CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('ok')`); err != nil {
		rw.Close()
		t.Fatalf("write special path: %v", err)
	}
	ro, err := OpenReadOnly(specialPath, testKey())
	if err != nil {
		rw.Close()
		t.Fatalf("OpenReadOnly special path: %v", err)
	}
	var got string
	if err := ro.QueryRow(`SELECT v FROM t`).Scan(&got); err != nil || got != "ok" {
		ro.Close()
		rw.Close()
		t.Fatalf("read special path: got %q, err=%v", got, err)
	}
	ro.Close()
	rw.Close()

	upperURI := "FILE:" + filepath.Join(t.TempDir(), "upper.db") + "?cache=shared"
	urw, err := Open(upperURI, testKey())
	if err != nil {
		t.Fatalf("Open uppercase FILE URI: %v", err)
	}
	if _, err := urw.Exec(`CREATE TABLE u (v TEXT); INSERT INTO u VALUES ('upper-ok')`); err != nil {
		urw.Close()
		t.Fatalf("write uppercase FILE URI: %v", err)
	}
	uro, err := OpenReadOnly(upperURI, testKey())
	if err != nil {
		urw.Close()
		t.Fatalf("OpenReadOnly uppercase FILE URI: %v", err)
	}
	var ugot string
	if err := uro.QueryRow(`SELECT v FROM u`).Scan(&ugot); err != nil || ugot != "upper-ok" {
		uro.Close()
		urw.Close()
		t.Fatalf("read uppercase FILE URI: got %q, err=%v", ugot, err)
	}
	uro.Close()
	urw.Close()
}

func TestStorePragmasAndReadPoolReopen(t *testing.T) {
	p := filepath.Join(t.TempDir(), "pragmas.db")
	key := testKey()
	st, err := New(p, key)
	if err != nil {
		t.Fatalf("New initial: %v", err)
	}
	var memSec, walLimit, wCache, rCache, queryOnly, wBusy, rBusy int
	if err := st.DB.QueryRow(`PRAGMA cipher_memory_security`).Scan(&memSec); err != nil {
		t.Fatalf("cipher_memory_security: %v", err)
	}
	if memSec != 0 {
		t.Fatalf("expected cipher_memory_security=0, got %d", memSec)
	}
	if err := st.DB.QueryRow(`PRAGMA journal_size_limit`).Scan(&walLimit); err != nil {
		t.Fatalf("journal_size_limit: %v", err)
	}
	if walLimit != 8388608 {
		t.Fatalf("expected journal_size_limit=8388608, got %d", walLimit)
	}
	if err := st.DB.QueryRow(`PRAGMA cache_size`).Scan(&wCache); err != nil {
		t.Fatalf("writer cache_size: %v", err)
	}
	if wCache != -4096 {
		t.Fatalf("expected writer cache_size=-4096, got %d", wCache)
	}
	if err := st.DB.QueryRow(`PRAGMA busy_timeout`).Scan(&wBusy); err != nil {
		t.Fatalf("writer busy_timeout: %v", err)
	}
	if wBusy != 5000 {
		t.Fatalf("expected writer busy_timeout=5000, got %d", wBusy)
	}
	if st.ReadDB == nil {
		t.Fatal("expected ReadDB to be non-nil on initial open")
	}
	if err := st.ReadDB.QueryRow(`PRAGMA cache_size`).Scan(&rCache); err != nil {
		t.Fatalf("reader cache_size: %v", err)
	}
	if rCache != -4096 {
		t.Fatalf("expected reader cache_size=-4096, got %d", rCache)
	}
	if err := st.ReadDB.QueryRow(`PRAGMA query_only`).Scan(&queryOnly); err != nil {
		t.Fatalf("reader query_only: %v", err)
	}
	if queryOnly != 1 {
		t.Fatalf("expected reader query_only=1, got %d", queryOnly)
	}
	if err := st.ReadDB.QueryRow(`PRAGMA busy_timeout`).Scan(&rBusy); err != nil {
		t.Fatalf("reader busy_timeout: %v", err)
	}
	if rBusy != 10000 {
		t.Fatalf("expected reader busy_timeout=10000, got %d", rBusy)
	}
	st.Close()

	// Reopen without -shm/-wal files (cleanly closed DB) and verify ReadDB is still established.
	st2, err := New(p, key)
	if err != nil {
		t.Fatalf("New reopen: %v", err)
	}
	defer st2.Close()
	if st2.ReadDB == nil {
		t.Fatal("expected ReadDB to be non-nil on reopen")
	}
	var one int
	if err := st2.ReadDB.QueryRow(`SELECT 1`).Scan(&one); err != nil || one != 1 {
		t.Fatalf("expected st2.ReadDB query to succeed before ShrinkMemory: %d, err=%v", one, err)
	}
	if open := st2.ReadDB.Stats().OpenConnections; open == 0 {
		t.Fatalf("expected >0 open reader conns before ShrinkMemory, got %d", open)
	}
	// ShrinkMemory should drop idle readers and must not spawn a throwaway reader connection.
	st2.ShrinkMemory(context.Background())
	if open := st2.ReadDB.Stats().OpenConnections; open != 0 {
		t.Fatalf("expected 0 open reader conns after ShrinkMemory, got %d", open)
	}
	st2.ShrinkMemory(context.Background())
	if open := st2.ReadDB.Stats().OpenConnections; open != 0 {
		t.Fatalf("expected ShrinkMemory on idle pool not to open a reader, got %d", open)
	}
}

func TestStoreOverlappedReadPoolAndCleanup(t *testing.T) {
	p := filepath.Join(t.TempDir(), "overlap.db")
	key := testKey()
	st1, err := New(p, key)
	if err != nil {
		t.Fatalf("New initial: %v", err)
	}
	st1Closed := false
	defer func() {
		if !st1Closed {
			st1.Close()
		}
	}()

	// Ensure -shm exists on disk (st1 is open in WAL mode) to exercise the overlapped OpenReadOnly branch.
	if _, err := os.Stat(p + "-shm"); err != nil {
		t.Fatalf("expected -shm to exist while store is open: %v", err)
	}
	st2, err := New(p, key)
	if err != nil {
		t.Fatalf("New overlapped with active -shm: %v", err)
	}
	if st2.ReadDB == nil {
		st2.Close()
		t.Fatal("expected ReadDB to be non-nil on overlapped open")
	}
	var queryOnly int
	if err := st2.ReadDB.QueryRow(`PRAGMA query_only`).Scan(&queryOnly); err != nil || queryOnly != 1 {
		st2.Close()
		t.Fatalf("expected overlapped ReadDB query_only=1, got %d (err=%v)", queryOnly, err)
	}
	st2.Close()

	// Exercise cleanupRO when Open fails (wrong key) while overlapped OpenReadOnly is in flight.
	wrongKey := make([]byte, 32)
	for i := range wrongKey {
		wrongKey[i] = byte(255 - i)
	}
	if bad, err := New(p, wrongKey); err == nil {
		bad.Close()
		t.Fatal("expected New with wrong key to fail")
	}

	// Close st1, create a stale 0-byte -shm file to trigger overlapped OpenReadOnly error + sequential retry.
	st1.Close()
	st1Closed = true
	if err := os.WriteFile(p+"-shm", nil, 0600); err != nil {
		t.Fatalf("write stale -shm: %v", err)
	}
	st3, err := New(p, key)
	if err != nil {
		t.Fatalf("New with stale -shm: %v", err)
	}
	defer st3.Close()
	if st3.ReadDB == nil {
		t.Fatal("expected ReadDB to recover via sequential retry after stale -shm")
	}
	var recovered int
	if err := st3.ReadDB.QueryRow(`SELECT 1`).Scan(&recovered); err != nil || recovered != 1 {
		t.Fatalf("expected recovered st3.ReadDB to be queryable: %d, err=%v", recovered, err)
	}
}
