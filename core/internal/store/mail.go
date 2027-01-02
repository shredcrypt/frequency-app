package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"strings"
)

// MailMeta is the email-specific part of a message row (kind = "email").
type MailMeta struct {
	Subject  string   `json:"subject"`
	From     string   `json:"from"`
	To       []string `json:"to"`
	Cc       []string `json:"cc"`
	Bcc      []string `json:"bcc,omitempty"`
	ReplyTo  string   `json:"reply_to,omitempty"`
	Labels   []string `json:"labels"`
	Snippet  string   `json:"snippet"`
	RFCID    string   `json:"rfc_id"` // Message-ID header
	Refs     string   `json:"refs"`   // References header
	HasBody  bool     `json:"has_body"`
}

func jsStrings(v []string) string {
	if len(v) == 0 {
		return "[]"
	}
	b, _ := json.Marshal(v)
	return string(b)
}

func js(v any) string {
	b, _ := json.Marshal(v)
	if string(b) == "null" {
		return "[]"
	}
	return string(b)
}

func (s *Store) PutMailMeta(ctx context.Context, messageID int64, m MailMeta) error {
	_, err := s.DB.ExecContext(ctx, `
		INSERT INTO mail_meta (message_id, subject, from_addr, to_addrs, cc_addrs, bcc_addrs, reply_to_addr, labels, snippet, rfc_id, refs, body_fetched)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (message_id) DO UPDATE SET subject = excluded.subject, from_addr = excluded.from_addr,
			to_addrs = excluded.to_addrs, cc_addrs = excluded.cc_addrs, bcc_addrs = excluded.bcc_addrs,
			reply_to_addr = excluded.reply_to_addr, labels = excluded.labels, snippet = excluded.snippet,
			rfc_id = excluded.rfc_id, refs = excluded.refs`,
		messageID, m.Subject, m.From, jsStrings(m.To), jsStrings(m.Cc), jsStrings(m.Bcc), m.ReplyTo, jsStrings(m.Labels), m.Snippet, m.RFCID, m.Refs, m.HasBody)
	return err
}

func (s *Store) MailMeta(ctx context.Context, messageID int64) (MailMeta, error) {
	var m MailMeta
	var to, cc, bcc, labels string
	err := s.DB.QueryRowContext(ctx, `SELECT subject, from_addr, to_addrs, cc_addrs, bcc_addrs, reply_to_addr, labels, snippet, rfc_id, refs, body_fetched FROM mail_meta WHERE message_id = ?`, messageID).
		Scan(&m.Subject, &m.From, &to, &cc, &bcc, &m.ReplyTo, &labels, &m.Snippet, &m.RFCID, &m.Refs, &m.HasBody)
	_ = json.Unmarshal([]byte(to), &m.To)
	_ = json.Unmarshal([]byte(cc), &m.Cc)
	_ = json.Unmarshal([]byte(bcc), &m.Bcc)
	_ = json.Unmarshal([]byte(labels), &m.Labels)
	return m, err
}

func (s *Store) MailLabels(ctx context.Context, messageID int64) ([]string, error) {
	var raw string
	if err := s.DB.QueryRowContext(ctx, `SELECT labels FROM mail_meta WHERE message_id = ?`, messageID).Scan(&raw); err != nil {
		return nil, err
	}
	var labels []string
	_ = json.Unmarshal([]byte(raw), &labels)
	return labels, nil
}

func (s *Store) SetMailLabels(ctx context.Context, messageID int64, labels []string) error {
	enc := jsStrings(labels)
	_, err := s.DB.ExecContext(ctx, `UPDATE mail_meta SET labels = ? WHERE message_id = ? AND labels != ?`, enc, messageID, enc)
	return err
}

// MailBody is the decoded content, fetched lazily when you open a message.
type MailBody struct {
	Text        string           `json:"text"`
	HTML        string           `json:"html"`
	Attachments []MailAttachment `json:"attachments"`
}

type MailAttachment struct {
	Name   string `json:"name"`
	Mime   string `json:"mime"`
	Size   int64  `json:"size"`
	Ref    string `json:"ref"` // connector handle for download
	Inline bool   `json:"inline,omitempty"`
	CID    string `json:"cid,omitempty"`
}

func (s *Store) PutMailBody(ctx context.Context, messageID int64, b MailBody) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO mail_bodies (message_id, text, html, attachments) VALUES (?, ?, ?, ?)
		ON CONFLICT (message_id) DO UPDATE SET text = excluded.text, html = excluded.html, attachments = excluded.attachments`,
		messageID, b.Text, b.HTML, js(b.Attachments)); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE mail_meta SET body_fetched = 1 WHERE message_id = ?`, messageID); err != nil {
		return err
	}
	// Full text into the search index (body column feeds FTS via trigger).
	if b.Text != "" {
		if _, err := tx.ExecContext(ctx, `UPDATE messages SET body = ? WHERE id = ?`, b.Text, messageID); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) MailBody(ctx context.Context, messageID int64) (MailBody, bool, error) {
	var b MailBody
	var atts string
	err := s.DB.QueryRowContext(ctx, `SELECT text, html, attachments FROM mail_bodies WHERE message_id = ?`, messageID).Scan(&b.Text, &b.HTML, &atts)
	if errors.Is(err, sql.ErrNoRows) {
		return b, false, nil
	}
	_ = json.Unmarshal([]byte(atts), &b.Attachments)
	return b, err == nil, err
}

// MessageByRemote finds a message by its network id within an account.
func (s *Store) MessageByRemote(ctx context.Context, accountID int64, remoteID string) (msgID, chatID int64, err error) {
	err = s.DB.QueryRowContext(ctx, `
		SELECT m.id, m.chat_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND m.remote_id = ?`, accountID, remoteID).Scan(&msgID, &chatID)
	return
}

// Standard mail folder bitmask values stored in chats.mail_flags (migration v6).
const (
	MailFlagDraft = 1
	MailFlagSent  = 2
	MailFlagSpam  = 4
	MailFlagTrash = 8
	MailFlagInbox = 16
)

// RemoteMessageIDs lists the service's own ids of every message in these chats.
func (s *Store) RemoteMessageIDs(ctx context.Context, accountID int64, chatRemoteIDs []string) ([]string, error) {
	var out []string
	for chunk := range slices.Chunk(chatRemoteIDs, 500) {
		args := []any{accountID}
		for _, id := range chunk {
			args = append(args, id)
		}
		rows, err := s.DB.QueryContext(ctx, `
			SELECT m.remote_id FROM messages m JOIN chats c ON c.id = m.chat_id
			WHERE c.account_id = ? AND c.remote_id IN (`+strings.TrimSuffix(strings.Repeat("?,", len(chunk)), ",")+`)
			AND m.remote_id IS NOT NULL AND m.remote_id != ''`, args...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return nil, err
			}
			out = append(out, id)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// RecomputeMailThread derives unread/archived/mail_flags for a mail thread from its messages' labels,
// so Gmail (or the IMAP server) stays the source of truth.
func (s *Store) RecomputeMailThread(ctx context.Context, chatID int64) error {
	var unread, flags int
	err := s.DB.QueryRowContext(ctx, `
		SELECT
			COALESCE(SUM(CASE WHEN mm.labels LIKE '%"UNREAD"%' THEN 1 ELSE 0 END), 0),
			COALESCE(
				MAX(CASE WHEN mm.labels LIKE '%"DRAFT"%' THEN 1 ELSE 0 END) |
				MAX(CASE WHEN mm.labels LIKE '%"SENT"%'  THEN 2 ELSE 0 END) |
				MAX(CASE WHEN mm.labels LIKE '%"SPAM"%'  THEN 4 ELSE 0 END) |
				MAX(CASE WHEN mm.labels LIKE '%"TRASH"%' THEN 8 ELSE 0 END) |
				MAX(CASE WHEN mm.labels LIKE '%"INBOX"%' THEN 16 ELSE 0 END),
				0
			)
		FROM messages m JOIN mail_meta mm ON mm.message_id = m.id
		WHERE m.chat_id = ?`, chatID).Scan(&unread, &flags)
	if err != nil {
		return err
	}
	archived := 1
	if (flags & MailFlagInbox) != 0 {
		archived = 0
	}
	_, err = s.DB.ExecContext(ctx, `
		UPDATE chats SET unread = ?, archived = ?, mail_flags = ?, marked_unread = 0
		WHERE id = ? AND (unread != ? OR archived != ? OR mail_flags != ? OR marked_unread != 0)`,
		unread, archived, flags, chatID, unread, archived, flags)
	return err
}

// ---- secrets (OAuth refresh tokens, IMAP passwords) — inside the encrypted database ----

func (s *Store) SetSecret(ctx context.Context, accountID int64, key, value string) error {
	_, err := s.DB.ExecContext(ctx, `INSERT INTO secrets (account_id, key, value) VALUES (?, ?, ?) ON CONFLICT (account_id, key) DO UPDATE SET value = excluded.value`, accountID, key, value)
	return err
}

func (s *Store) Secret(ctx context.Context, accountID int64, key string) (string, error) {
	var v string
	err := s.DB.QueryRowContext(ctx, `SELECT value FROM secrets WHERE account_id = ? AND key = ?`, accountID, key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return v, err
}

func (s *Store) DeleteAccount(ctx context.Context, id int64) error {
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if txHasTable(ctx, tx, "ai_feedback") {
		if _, err := tx.ExecContext(ctx, `DELETE FROM ai_feedback WHERE chat_id IN (SELECT id FROM chats WHERE account_id = ?)`, id); err != nil {
			return err
		}
	}
	if txHasTable(ctx, tx, "ai_drafts") {
		if _, err := tx.ExecContext(ctx, `DELETE FROM ai_drafts WHERE chat_id IN (SELECT id FROM chats WHERE account_id = ?)`, id); err != nil {
			return err
		}
	}
	for _, q := range []string{
		`DELETE FROM secrets WHERE account_id = ?`,
		`DELETE FROM sync_state WHERE account_id = ?`,
		`DELETE FROM outbox WHERE account_id = ?`,
		`DELETE FROM accounts WHERE id = ?`,
	} {
		if _, err := tx.ExecContext(ctx, q, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// RekeyChat changes a chat's remote id (a new email gets its Gmail thread id after sending).
func (s *Store) RekeyChat(ctx context.Context, chatID int64, remoteID string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE chats SET remote_id = ? WHERE id = ?`, remoteID, chatID)
	return err
}

func (s *Store) SetAccountConfig(ctx context.Context, id int64, config string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE accounts SET config = ? WHERE id = ?`, config, id)
	return err
}

// MessageCount is how many messages a chat has stored.
func (s *Store) MessageCount(ctx context.Context, chatID int64) int {
	var n int
	_ = s.DB.QueryRowContext(ctx, `SELECT count(*) FROM messages WHERE chat_id = ?`, chatID).Scan(&n)
	return n
}

// MarkBounced flags your latest email in a thread (sent at or before ts) as not delivered, with the
// mail server's reason. Returns the message id, or 0 if there's no email of yours to flag.
func (s *Store) MarkBounced(ctx context.Context, chatID, ts int64, reason string) (int64, error) {
	var id int64
	var status string
	err := s.DB.QueryRowContext(ctx, `SELECT id, status FROM messages WHERE chat_id = ? AND is_from_me = 1 AND kind = 'email' AND ts <= ?
		ORDER BY ts DESC LIMIT 1`, chatID, ts).Scan(&id, &status)
	if err != nil {
		return 0, nil // nothing of yours in this thread
	}
	if status == "bounced" {
		return id, nil
	}
	_, err = s.DB.ExecContext(ctx, `UPDATE messages SET status = 'bounced', error = ? WHERE id = ?`, reason, id)
	return id, err
}

// RecentSentThreads: threads (remote ids) where you sent an email since sinceMs, newest first.
func (s *Store) RecentSentThreads(ctx context.Context, accountID, sinceMs int64) ([]string, error) {
	rows, err := s.DB.QueryContext(ctx, `SELECT c.remote_id FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND m.is_from_me = 1 AND m.kind = 'email' AND m.ts >= ? AND c.remote_id NOT LIKE 'new:%'
		GROUP BY c.remote_id ORDER BY MAX(m.ts) DESC LIMIT 20`, accountID, sinceMs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var r string
		if rows.Scan(&r) == nil {
			out = append(out, r)
		}
	}
	return out, rows.Err()
}

// RecentSentEmails: ids and statuses of emails you sent since sinceMs (newest first, max 20).
func (s *Store) RecentSentEmails(ctx context.Context, accountID, sinceMs int64) (ids []int64, statuses []string, err error) {
	rows, err := s.DB.QueryContext(ctx, `SELECT m.id, m.status FROM messages m JOIN chats c ON c.id = m.chat_id
		WHERE c.account_id = ? AND m.is_from_me = 1 AND m.kind = 'email' AND m.ts >= ? ORDER BY m.ts DESC LIMIT 20`, accountID, sinceMs)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id int64
		var st string
		if rows.Scan(&id, &st) == nil {
			ids, statuses = append(ids, id), append(statuses, st)
		}
	}
	return ids, statuses, rows.Err()
}

// ChatByRemote finds a chat by its network id (a Gmail thread id, for mail).
func (s *Store) ChatByRemote(ctx context.Context, accountID int64, remoteID string) (int64, error) {
	var id int64
	err := s.DB.QueryRowContext(ctx, `SELECT id FROM chats WHERE account_id = ? AND remote_id = ?`, accountID, remoteID).Scan(&id)
	return id, err
}
