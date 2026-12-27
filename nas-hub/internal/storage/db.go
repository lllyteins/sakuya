package storage

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	_ "modernc.org/sqlite"
)

const schemaDDL = `
CREATE TABLE IF NOT EXISTS raw_events (
    device_id       TEXT NOT NULL,
    seq             INTEGER NOT NULL,
    hub_seq         INTEGER NOT NULL DEFAULT 0,
    event_id        TEXT NOT NULL UNIQUE,
    scope           TEXT NOT NULL,
    kind            TEXT NOT NULL,
    payload_json    TEXT NOT NULL,
    created_at_ms   INTEGER NOT NULL,
    nas_acked       INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (device_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_raw_events_unacked ON raw_events(nas_acked, created_at_ms);

CREATE TABLE IF NOT EXISTS sync_receipts (
    device_id       TEXT NOT NULL,
    seq             INTEGER NOT NULL,
    event_id        TEXT NOT NULL UNIQUE,
    scope           TEXT NOT NULL,
    kind            TEXT NOT NULL,
    payload_sha256  TEXT NOT NULL,
    PRIMARY KEY (device_id, seq)
);

CREATE TABLE IF NOT EXISTS memory_cards (
    card_id             TEXT PRIMARY KEY,
    scope               TEXT NOT NULL,
    kind                TEXT NOT NULL,
    status              TEXT NOT NULL DEFAULT 'current',
    row_rev             INTEGER NOT NULL DEFAULT 1,
    current_basis_seq   INTEGER NOT NULL,
    title               TEXT NOT NULL,
    body_text           TEXT NOT NULL,
    keywords_json       TEXT NOT NULL,
    evidence_json       TEXT NOT NULL,
    pinned              INTEGER NOT NULL DEFAULT 0,
    expires_at_ms       INTEGER,
    updated_at_ms       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_memory_scope_status ON memory_cards(scope, status, expires_at_ms);

CREATE VIRTUAL TABLE IF NOT EXISTS memory_cards_fts USING fts5(
    card_id UNINDEXED,
    scope UNINDEXED,
    title,
    body_text,
    keywords_json,
    tokenize = 'unicode61'
);

CREATE TABLE IF NOT EXISTS lexicon_entries (
    term            TEXT PRIMARY KEY,
    scope           TEXT NOT NULL DEFAULT 'real:family',
    category        TEXT NOT NULL,
    pinyin_norm     TEXT NOT NULL,
    wrong_aliases   TEXT NOT NULL DEFAULT '[]',
    logit_boost     REAL NOT NULL DEFAULT 2.0,
    hit_count       INTEGER NOT NULL DEFAULT 1,
    updated_at_ms   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_lexicon_pinyin ON lexicon_entries(pinyin_norm);

CREATE TABLE IF NOT EXISTS face_anchors (
    anchor_id       TEXT PRIMARY KEY,
    person_id       TEXT NOT NULL,
    display_name    TEXT NOT NULL,
    age_stage_tag   TEXT,
    embedding_f32   BLOB NOT NULL,
    created_at_ms   INTEGER NOT NULL,
    active          INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS mcp_tools_catalog (
    tool_name           TEXT PRIMARY KEY,
    server_id           TEXT NOT NULL,
    delivery_mode       TEXT NOT NULL,
    description         TEXT NOT NULL,
    input_schema_json   TEXT NOT NULL,
    embedding_f32       BLOB NOT NULL,
    enabled             INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS mcp_outbox (
    job_id          TEXT PRIMARY KEY,
    tool_name       TEXT NOT NULL,
    args_json       TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'queued',
    result_summary  TEXT,
    session_key     TEXT NOT NULL DEFAULT '',
    created_at_ms   INTEGER NOT NULL,
    updated_at_ms   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_cursors (
    peer_id         TEXT PRIMARY KEY,
    last_pulled_seq INTEGER NOT NULL DEFAULT 0,
    last_pushed_seq INTEGER NOT NULL DEFAULT 0,
    kb_revision     INTEGER NOT NULL DEFAULT 0,
    synced_at_ms    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS hub_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS error_fingerprints (
    fingerprint   TEXT PRIMARY KEY,
    sample_msg    TEXT NOT NULL,
    count         INTEGER NOT NULL DEFAULT 1,
    first_seen_ms INTEGER NOT NULL,
    last_seen_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS billing_logs (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    model         TEXT NOT NULL,
    input_tokens  INTEGER NOT NULL,
    output_tokens INTEGER NOT NULL,
    cost_usd      REAL NOT NULL,
    created_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS billing_monthly (
    month_ym      TEXT NOT NULL,
    model         TEXT NOT NULL,
    input_tokens  INTEGER NOT NULL,
    output_tokens INTEGER NOT NULL,
    cost_usd      REAL NOT NULL,
    PRIMARY KEY (month_ym, model)
);

CREATE TABLE IF NOT EXISTS dist_targets (
    asset_id      TEXT NOT NULL,
    asset_kind    TEXT NOT NULL,
    device_id     TEXT NOT NULL,
    auto_sync     INTEGER NOT NULL DEFAULT 1,
    updated_at_ms INTEGER NOT NULL,
    PRIMARY KEY (asset_id, device_id)
);
`

type Store struct {
	DB      *sql.DB
	DBPath  string
	writeMu sync.Mutex
}

func Open(dbPath string) (*Store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, fmt.Errorf("mkdir db dir: %w", err)
	}
	// Single open connection avoids SQLITE_BUSY under concurrent Go goroutines on WAL.
	dsn := fmt.Sprintf("file:%s?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=auto_vacuum(INCREMENTAL)&_pragma=foreign_keys(ON)", dbPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	pragmas := []string{
		"PRAGMA journal_mode = WAL;",
		"PRAGMA synchronous = NORMAL;",
		"PRAGMA auto_vacuum = INCREMENTAL;",
		"PRAGMA foreign_keys = ON;",
	}
	for _, p := range pragmas {
		if _, err := db.Exec(p); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("exec %s: %w", p, err)
		}
	}
	if _, err := db.Exec(schemaDDL); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}
	// Idempotent migration for pre-Spec-5 databases missing raw_events.hub_seq.
	// The hub_seq index must be created after the ALTER, otherwise opening an old
	// database fails in schemaDDL with "no such column: hub_seq".
	hasHubSeq, err := tableHasColumn(db, "raw_events", "hub_seq")
	if err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("inspect raw_events schema: %w", err)
	}
	if !hasHubSeq {
		if _, err := db.Exec(`ALTER TABLE raw_events ADD COLUMN hub_seq INTEGER NOT NULL DEFAULT 0`); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("migrate raw_events.hub_seq: %w", err)
		}
	}
	if _, err := db.Exec(`CREATE INDEX IF NOT EXISTS idx_raw_events_hub_seq ON raw_events(hub_seq)`); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("create raw_events hub_seq index: %w", err)
	}
	// Idempotent migration for pre-Audit-4 databases: long MCP turns keep their
	// agent session key so DispatchQueued can poll GET /mcp/:backend/jobs/:key.
	hasSessionKey, err := tableHasColumn(db, "mcp_outbox", "session_key")
	if err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("inspect mcp_outbox schema: %w", err)
	}
	if !hasSessionKey {
		if _, err := db.Exec(`ALTER TABLE mcp_outbox ADD COLUMN session_key TEXT NOT NULL DEFAULT ''`); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("migrate mcp_outbox.session_key: %w", err)
		}
	}

	if _, err := db.Exec(`INSERT OR IGNORE INTO hub_meta(key, value) VALUES ('kb_revision', '0')`); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init kb_revision: %w", err)
	}
	if _, err := db.Exec(`INSERT OR IGNORE INTO hub_meta(key, value) VALUES ('next_hub_seq', '0')`); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init next_hub_seq: %w", err)
	}
	if err := ensureSyncHubID(db); err != nil {
		_ = db.Close()
		return nil, err
	}
	return &Store{DB: db, DBPath: dbPath}, nil
}

func ensureSyncHubID(db *sql.DB) error {
	var existing string
	err := db.QueryRow(`SELECT value FROM hub_meta WHERE key = 'sync_hub_id'`).Scan(&existing)
	if err == nil && strings.TrimSpace(existing) != "" {
		return nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return fmt.Errorf("read sync_hub_id: %w", err)
	}
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return fmt.Errorf("generate sync_hub_id: %w", err)
	}
	hubID := hex.EncodeToString(raw[:])
	if _, err := db.Exec(`
		INSERT INTO hub_meta(key, value) VALUES ('sync_hub_id', ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value WHERE TRIM(hub_meta.value) = ''`, hubID); err != nil {
		return fmt.Errorf("init sync_hub_id: %w", err)
	}
	return nil
}

func tableHasColumn(db *sql.DB, table, column string) (bool, error) {
	rows, err := db.Query(fmt.Sprintf(`PRAGMA table_info(%s)`, table))
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var (
			cid        int
			name       string
			colType    string
			notNull    int
			defaultV   sql.NullString
			primaryKey int
		)
		if err := rows.Scan(&cid, &name, &colType, &notNull, &defaultV, &primaryKey); err != nil {
			return false, err
		}
		if name == column {
			return true, nil
		}
	}
	return false, rows.Err()
}

func (s *Store) Close() error {
	return s.DB.Close()
}

// WithWriteTx serializes multi-statement write transactions on the single SQLite writer.
func (s *Store) WithWriteTx(ctx context.Context, fn func(tx *sql.Tx) error) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()

	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}

func (s *Store) KBRevision(ctx context.Context) (int64, error) {
	var rev int64
	err := s.DB.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM hub_meta WHERE key = 'kb_revision'`).Scan(&rev)
	return rev, err
}

// SyncHubID returns the permanent, immutable 32-char lowercase hex identifier for this NAS hub DB.
func (s *Store) SyncHubID(ctx context.Context) (string, error) {
	var id string
	err := s.DB.QueryRowContext(ctx, `SELECT value FROM hub_meta WHERE key = 'sync_hub_id'`).Scan(&id)
	if err != nil {
		return "", err
	}
	id = strings.TrimSpace(id)
	if id == "" {
		return "", errors.New("sync_hub_id not initialized")
	}
	return id, nil
}

func (s *Store) BumpKBRevisionTx(ctx context.Context, tx *sql.Tx) (int64, error) {
	if _, err := tx.ExecContext(ctx, `UPDATE hub_meta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'kb_revision'`); err != nil {
		return 0, err
	}
	var rev int64
	err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM hub_meta WHERE key = 'kb_revision'`).Scan(&rev)
	return rev, err
}

// NextHubSeqTx allocates a globally monotonic NAS ingestion sequence number (Spec-5).
func (s *Store) NextHubSeqTx(ctx context.Context, tx *sql.Tx) (int64, error) {
	if _, err := tx.ExecContext(ctx, `UPDATE hub_meta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'next_hub_seq'`); err != nil {
		return 0, err
	}
	var seq int64
	err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM hub_meta WHERE key = 'next_hub_seq'`).Scan(&seq)
	return seq, err
}

func (s *Store) GetMeta(ctx context.Context, key string) (string, error) {
	var val string
	err := s.DB.QueryRowContext(ctx, `SELECT value FROM hub_meta WHERE key = ?`, key).Scan(&val)
	if err == sql.ErrNoRows {
		return "", nil
	}
	return val, err
}

func (s *Store) SetMeta(ctx context.Context, key, value string) error {
	return s.WithWriteTx(ctx, func(tx *sql.Tx) error {
		_, err := tx.ExecContext(ctx, `
			INSERT INTO hub_meta(key, value) VALUES (?, ?)
			ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
		return err
	})
}

// CheckpointAndVacuum zeroes the WAL file and reclaims incremental pages.
func (s *Store) CheckpointAndVacuum(ctx context.Context) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if _, err := s.DB.ExecContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE);`); err != nil {
		return err
	}
	_, err := s.DB.ExecContext(ctx, `PRAGMA incremental_vacuum(500);`)
	return err
}
