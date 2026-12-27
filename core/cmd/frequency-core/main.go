// frequency-core is the single network engine behind Frequency.app.
//
// It is launched by the app with stdin/stdout as its only control channel:
// the first stdin line is the 32-byte database key (hex) from the Keychain,
// then both sides speak JSON-lines RPC. When the app goes away (EOF) the core exits.
package main

import (
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"syscall"
	"time"

	"frequency/core/internal/connector"
	"frequency/core/internal/connectors/fanvue"
	"frequency/core/internal/connectors/gmail"
	"frequency/core/internal/connectors/imap"
	"frequency/core/internal/connectors/imessage"
	"frequency/core/internal/connectors/linkedin"
	"frequency/core/internal/connectors/messenger"
	signalconn "frequency/core/internal/connectors/signal"
	"frequency/core/internal/connectors/telegram"
	"frequency/core/internal/connectors/whatsapp"
	"frequency/core/internal/engine"
	"frequency/core/internal/ipc"
	"frequency/core/internal/linkpreview"
	"frequency/core/internal/store"
)

func main() {
	dataDir := flag.String("data-dir", defaultDataDir(), "directory for the encrypted database")
	agent := flag.String("imessage-agent", sibling("IMessageAgent"), "path to the IMessageAgent helper")
	// The empty test app passes this: it has no iMessage, so it never reads your Messages history
	// and its helper never asks macOS for Contacts access.
	noIMessage := flag.Bool("no-imessage", false, "run without iMessage (the empty test app)")
	flag.Parse()

	// RAM rules: soft-limit for the Go heap and an eager GC.
	debug.SetMemoryLimit(120 << 20)
	debug.SetGCPercent(50)

	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo})))
	if err := run(*dataDir, *agent, *noIMessage); err != nil {
		slog.Error("fatal", "err", err)
		os.Exit(1)
	}
}

func run(dataDir, agentPath string, noIMessage bool) error {
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(dataDir, 0o700)

	peer := ipc.NewPeer(os.Stdin, os.Stdout)
	line, err := peer.ReadLine()
	if err != nil {
		return fmt.Errorf("reading key: %w", err)
	}
	key, err := hex.DecodeString(strings.TrimSpace(string(line)))
	if err != nil || len(key) != 32 {
		return fmt.Errorf("bad key handshake")
	}

	// Open frequency.db and state.db concurrently so their SQLCipher PBKDF2 handshakes overlap.
	var (
		st      *store.Store
		stErr   error
		stateDB *sql.DB
		stateEr error
		openWG  sync.WaitGroup
	)
	openWG.Add(2)
	go func() {
		defer openWG.Done()
		st, stErr = store.New(filepath.Join(dataDir, "frequency.db"), key)
	}()
	go func() {
		defer openWG.Done()
		stateDB, stateEr = store.Open(filepath.Join(dataDir, "state.db"), key)
	}()
	openWG.Wait()
	clear(key) // both databases are open; drop our copy of the key
	if stErr != nil {
		if stateDB != nil {
			stateDB.Close()
		}
		return stErr
	}
	defer st.Close()
	if stateEr != nil {
		return stateEr
	}
	defer stateDB.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// First run: iMessage needs no login, so add it automatically (not in the test app).
	if noIMessage {
		removeIMessage(ctx, st)
	} else if accts, err := st.Accounts(ctx); err == nil && len(accts) == 0 {
		_, _ = st.UpsertAccount(ctx, "imessage", "local", "iMessage")
	}

	stateDB.SetMaxOpenConns(2) // lower SQLCipher page-cache footprint while still allowing concurrent reads
	stateDB.SetMaxIdleConns(2) // match MaxOpenConns so warmed connections stay hot with zero KDF churn
	wa := whatsapp.NewHub(stateDB)
	sig := signalconn.NewHub(stateDB)
	tgHub := telegram.NewHub(st, stateDB)

	hub := gmail.NewHub(st)
	imessageFactory := imessage.New(agentPath)
	if noIMessage {
		imessageFactory = func(store.Account, connector.Sink) (connector.Connector, error) {
			return nil, errors.New("iMessage is off in the test app, so it never sees your messages.")
		}
	}
	eng := engine.New(st, peer, map[string]engine.Factory{
		"imessage":  imessageFactory,
		"gmail":     gmail.Factory(hub),
		"imap":      imap.Factory,
		"whatsapp":  whatsapp.Factory(wa),
		"signal":    signalconn.Factory(sig),
		"telegram":  telegram.Factory(tgHub),
		"linkedin":  linkedin.Factory,
		"fanvue":    fanvue.Factory,
		"messenger": messenger.Factory(wa),
	}, dataDir)
	eng.Gmail = hub
	eng.Previews = linkpreview.New(st.DB, dataDir)
	eng.OnMemoryTrim = func(ctx context.Context) {
		// Trim only already-idle stateDB connections so trim never opens a new SQLCipher
		// connection or competes with active connectors for the 2-connection pool.
		n := min(stateDB.Stats().Idle, 2)
		if n <= 0 {
			return
		}
		trimCtx, cancel := context.WithTimeout(ctx, 250*time.Millisecond)
		defer cancel()
		conns := make([]*sql.Conn, 0, n)
		for range n {
			c, err := stateDB.Conn(trimCtx)
			if err != nil {
				break
			}
			_, _ = c.ExecContext(trimCtx, `PRAGMA shrink_memory`)
			conns = append(conns, c)
		}
		for _, c := range conns {
			_ = c.Close()
		}
	}
	tgHub.AskPassword = eng.AskPassword("telegram")
	eng.Linkers = map[string]engine.Linker{"whatsapp": wa, "signal": sig, "telegram": tgHub}
	hub.OnProblem(func(msg string) { _ = peer.Emit("notice", map[string]any{"text": msg}) })
	if err := eng.Start(ctx); err != nil {
		return err
	}
	// Start the local AI relay concurrently so it never delays the ready handshake,
	// and wait for it to stop before eng.StopAll() and database Close().
	var relayWG sync.WaitGroup
	defer func() {
		cancel()
		relayWG.Wait()
		eng.StopAll()
	}()
	relayWG.Add(1)
	go func() {
		defer relayWG.Done()
		_ = eng.StartAIRelay(ctx)
	}()

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	done := make(chan error, 1)
	go func() { done <- peer.Run(eng.Handle, nil) }()
	_ = peer.Emit("ready", map[string]any{"version": 1})
	slog.Info("core ready")
	select {
	case err := <-done:
		return err
	case <-sigs:
		return nil
	}
}

// removeIMessage takes out the iMessage account an older test app added by itself.
func removeIMessage(ctx context.Context, st *store.Store) {
	accts, err := st.Accounts(ctx)
	if err != nil {
		slog.Error("test app: couldn't list accounts to remove iMessage", "err", err)
		return
	}
	for _, a := range accts {
		if a.Network != "imessage" {
			continue
		}
		if err := st.DeleteAccount(ctx, a.ID); err != nil {
			slog.Error("test app: couldn't remove iMessage", "account", a.ID, "err", err)
			continue
		}
		slog.Info("test app: removed iMessage", "account", a.ID)
	}
	slog.Info("test app: running without iMessage")
}

func defaultDataDir() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "Application Support", "Frequency")
}

func sibling(name string) string {
	exe, err := os.Executable()
	if err != nil {
		return name
	}
	return filepath.Join(filepath.Dir(exe), name)
}
