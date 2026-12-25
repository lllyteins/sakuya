package storage_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/familypocket/nas-hub/internal/storage"
)

func TestLegacyDatabaseWithoutHubSeqMigrates(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "legacy.sqlite")
	legacy, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = legacy.Exec(`
		CREATE TABLE raw_events (
			device_id       TEXT NOT NULL,
			seq             INTEGER NOT NULL,
			event_id        TEXT NOT NULL UNIQUE,
			scope           TEXT NOT NULL,
			kind            TEXT NOT NULL,
			payload_json    TEXT NOT NULL,
			created_at_ms   INTEGER NOT NULL,
			nas_acked       INTEGER NOT NULL DEFAULT 0,
			PRIMARY KEY (device_id, seq)
		);
		INSERT INTO raw_events(device_id, seq, event_id, scope, kind, payload_json, created_at_ms)
		VALUES ('dev_husband', 1, 'old-ev', 'real:family', 'voice_note', '{}', 1);
		CREATE TABLE mcp_outbox (
			job_id          TEXT PRIMARY KEY,
			tool_name       TEXT NOT NULL,
			args_json       TEXT NOT NULL,
			state           TEXT NOT NULL DEFAULT 'queued',
			result_summary  TEXT,
			created_at_ms   INTEGER NOT NULL,
			updated_at_ms   INTEGER NOT NULL
		);
		INSERT INTO mcp_outbox(job_id, tool_name, args_json, state, created_at_ms, updated_at_ms)
		VALUES ('old-job', 'agy.dispatch_coding_task', '{}', 'queued', 1, 1);`)
	if err != nil {
		t.Fatal(err)
	}
	if err := legacy.Close(); err != nil {
		t.Fatal(err)
	}

	store, err := storage.Open(dbPath)
	if err != nil {
		t.Fatalf("opening legacy db failed: %v", err)
	}
	var hubSeq int64
	if err := store.DB.QueryRow(`SELECT hub_seq FROM raw_events WHERE event_id = 'old-ev'`).Scan(&hubSeq); err != nil {
		t.Fatalf("query migrated hub_seq: %v", err)
	}
	if hubSeq != 0 {
		t.Fatalf("expected legacy hub_seq default 0, got %d", hubSeq)
	}
	var indexCount int
	if err := store.DB.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_raw_events_hub_seq'`).Scan(&indexCount); err != nil {
		t.Fatal(err)
	}
	if indexCount != 1 {
		t.Fatalf("expected idx_raw_events_hub_seq to exist, count=%d", indexCount)
	}
	var sessionKey string
	if err := store.DB.QueryRow(`SELECT session_key FROM mcp_outbox WHERE job_id = 'old-job'`).Scan(&sessionKey); err != nil {
		t.Fatalf("query migrated mcp_outbox.session_key: %v", err)
	}
	if sessionKey != "" {
		t.Fatalf("expected legacy session_key default empty, got %q", sessionKey)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}

	// Re-opening an already migrated database must stay idempotent.
	again, err := storage.Open(dbPath)
	if err != nil {
		t.Fatalf("reopening migrated db failed: %v", err)
	}
	_ = again.Close()
}

func TestCASDedupeAndHashVerification(t *testing.T) {
	cas, err := storage.NewCASStore(filepath.Join(t.TempDir(), "cas"))
	if err != nil {
		t.Fatal(err)
	}
	data := []byte("baby photo raw bytes")
	sum := sha256.Sum256(data)
	hash := hex.EncodeToString(sum[:])

	exists, size, err := cas.Put(hash, bytes.NewReader(data))
	if err != nil || exists || size != int64(len(data)) {
		t.Fatalf("first put unexpected: exists=%v size=%d err=%v", exists, size, err)
	}

	// Second put with same hash must short-circuit as AlreadyExists.
	exists, size, err = cas.Put(hash, bytes.NewReader(data))
	if err != nil || !exists || size != int64(len(data)) {
		t.Fatalf("second put expected exists=true, got exists=%v size=%d err=%v", exists, size, err)
	}

	// Corrupted payload must fail with ErrHashMismatch.
	wrongSum := sha256.Sum256([]byte("different"))
	if _, _, err := cas.Put(hex.EncodeToString(wrongSum[:]), bytes.NewReader(data)); err == nil {
		t.Fatalf("expected hash mismatch error")
	}
}

func TestColdFlushAndGFSRetention(t *testing.T) {
	dir := t.TempDir()
	store, err := storage.Open(filepath.Join(dir, "hot", "hub.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()

	now := time.Date(2026, 12, 25, 3, 30, 0, 0, time.UTC)
	snapPath, err := store.ColdFlush(context.Background(), filepath.Join(dir, "cold"), now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(snapPath); err != nil {
		t.Fatalf("expected snapshot at %s: %v", snapPath, err)
	}

	// Create 45 daily fake snapshots and verify GFS prunes excess.
	snapDir := filepath.Join(dir, "cold", "snapshots")
	for i := 0; i < 45; i++ {
		d := now.AddDate(0, 0, -i).Format("2006-01-02")
		p := filepath.Join(snapDir, "family_hub_"+d+".sqlite.zst")
		if _, err := os.Stat(p); os.IsNotExist(err) {
			if err := os.WriteFile(p, []byte("zst"), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	removed, err := storage.PruneSnapshotsGFS(snapDir, now)
	if err != nil {
		t.Fatal(err)
	}
	if removed == 0 {
		t.Fatalf("expected GFS retention to prune excess daily snapshots")
	}
	entries, _ := os.ReadDir(snapDir)
	if len(entries) > 7+4+12 {
		t.Fatalf("retained %d snapshots, exceeds GFS bound", len(entries))
	}
}
