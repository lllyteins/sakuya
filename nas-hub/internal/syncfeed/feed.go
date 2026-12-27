package syncfeed

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/familypocket/nas-hub/internal/storage"
)

const MaxReceiptChecks = 128

// PayloadSHA256 computes the lowercase hex SHA-256 digest of the raw UTF-8 payload_json.
func PayloadSHA256(payloadJSON string) string {
	sum := sha256.Sum256([]byte(payloadJSON))
	return hex.EncodeToString(sum[:])
}

func normalizeSHA256(raw string) (string, bool) {
	s := strings.ToLower(strings.TrimSpace(raw))
	if len(s) != 64 {
		return "", false
	}
	if _, err := hex.DecodeString(s); err != nil {
		return "", false
	}
	return s, true
}

type RawEvent struct {
	DeviceID    string `json:"device_id"`
	Seq         int64  `json:"seq"`
	HubSeq      int64  `json:"hub_seq,omitempty"`
	EventID     string `json:"event_id"`
	Scope       string `json:"scope"`
	Kind        string `json:"kind"`
	PayloadJSON string `json:"payload_json"`
	CreatedAtMs int64  `json:"created_at_ms"`
}

type MemoryCard struct {
	CardID          string `json:"card_id"`
	Scope           string `json:"scope"`
	Kind            string `json:"kind"`
	Status          string `json:"status"`
	RowRev          int64  `json:"row_rev"`
	CurrentBasisSeq int64  `json:"current_basis_seq"`
	Title           string `json:"title"`
	BodyText        string `json:"body_text"`
	KeywordsJSON    string `json:"keywords_json"`
	EvidenceJSON    string `json:"evidence_json"`
	Pinned          int    `json:"pinned"`
	ExpiresAtMs     *int64 `json:"expires_at_ms,omitempty"`
	UpdatedAtMs     int64  `json:"updated_at_ms"`
}

type LexiconEntry struct {
	Term         string  `json:"term"`
	Scope        string  `json:"scope"`
	Category     string  `json:"category"`
	PinyinNorm   string  `json:"pinyin_norm"`
	WrongAliases string  `json:"wrong_aliases"`
	LogitBoost   float64 `json:"logit_boost"`
	HitCount     int     `json:"hit_count"`
	UpdatedAtMs  int64   `json:"updated_at_ms"`
}

type FaceAnchor struct {
	AnchorID     string  `json:"anchor_id"`
	PersonID     string  `json:"person_id"`
	DisplayName  string  `json:"display_name"`
	AgeStageTag  *string `json:"age_stage_tag,omitempty"`
	EmbeddingF32 []byte  `json:"embedding_f32"`
	CreatedAtMs  int64   `json:"created_at_ms"`
	Active       int     `json:"active"`
}

type MCPTool struct {
	ToolName        string `json:"tool_name"`
	ServerID        string `json:"server_id"`
	DeliveryMode    string `json:"delivery_mode"`
	Description     string `json:"description"`
	InputSchemaJSON string `json:"input_schema_json"`
	EmbeddingF32    []byte `json:"embedding_f32"`
	Enabled         int    `json:"enabled"`
}

type MCPOutboxJob struct {
	JobID         string  `json:"job_id"`
	ToolName      string  `json:"tool_name"`
	ArgsJSON      string  `json:"args_json"`
	State         string  `json:"state"`
	ResultSummary *string `json:"result_summary,omitempty"`
	SessionKey    string  `json:"session_key,omitempty"`
	CreatedAtMs   int64   `json:"created_at_ms"`
	UpdatedAtMs   int64   `json:"updated_at_ms"`
}

type ReceiptCheck struct {
	EventID       string `json:"event_id"`
	Scope         string `json:"scope"`
	Kind          string `json:"kind"`
	PayloadSHA256 string `json:"payload_sha256"`
}

type HandshakeRequest struct {
	DeviceID               string         `json:"device_id"`
	ExpectedHubID          string         `json:"expected_hub_id,omitempty"`
	LocalHeadSeq           int64          `json:"local_head_seq"`
	KBRevision             int64          `json:"kb_revision"`
	LexiconTs              int64          `json:"lexicon_ts"`
	VoicepacksManifestHash string         `json:"voicepacks_manifest_hash"`
	PendingOutboxCount     int            `json:"pending_outbox_count"`
	ReceiptChecks          []ReceiptCheck `json:"receipt_checks,omitempty"`
}

type HandshakeResponse struct {
	HubID              string           `json:"hub_id"`
	NASKnownSeq        int64            `json:"nas_known_seq"`
	KBRevision         int64            `json:"kb_revision"`
	NeedsPull          bool             `json:"needs_pull"`
	LatestLexiconTs    int64            `json:"latest_lexicon_ts"`
	OutboxUpdatesCount int              `json:"outbox_updates_count"`
	Receipts           map[string]int64 `json:"receipts"`
}

type PushRequest struct {
	ExpectedHubID string         `json:"expected_hub_id,omitempty"`
	DeviceID      string         `json:"device_id"`
	Events        []RawEvent     `json:"events"`
	OutboxJobs    []MCPOutboxJob `json:"outbox_jobs,omitempty"`
}

type PushResponse struct {
	HubID             string   `json:"hub_id"`
	ConfirmedEventIDs []string `json:"confirmed_event_ids"`
	AckedSeq          int64    `json:"acked_seq"`
	AcceptedCount     int      `json:"accepted_count"`
	OutboxQueued      int      `json:"outbox_queued"`
}

type PullResponse struct {
	HubID           string         `json:"hub_id"`
	KBRevision      int64          `json:"kb_revision"`
	MemoryCards     []MemoryCard   `json:"memory_cards"`
	LexiconEntries  []LexiconEntry `json:"lexicon_entries"`
	FaceAnchors     []FaceAnchor   `json:"face_anchors"`
	MCPToolsCatalog []MCPTool      `json:"mcp_tools_catalog"`
	MCPOutbox       []MCPOutboxJob `json:"mcp_outbox"`
}

type Service struct {
	store *storage.Store
}

func NewService(store *storage.Store) *Service {
	return &Service{store: store}
}

type rowQueryer interface {
	QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row
}

type eventEvidence struct {
	DeviceID      string
	Seq           int64
	EventID       string
	Scope         string
	Kind          string
	PayloadSHA256 string
}

func (s *Service) verifyHubID(ctx context.Context, expectedHubID string) (string, error) {
	hubID, err := s.store.SyncHubID(ctx)
	if err != nil {
		return "", err
	}
	if expectedHubID != "" && expectedHubID != hubID {
		return "", fmt.Errorf("%w: expected %q, actual %q", ErrHubMismatch, expectedHubID, hubID)
	}
	return hubID, nil
}

func knownSeqForDevice(ctx context.Context, q rowQueryer, deviceID string) (int64, error) {
	var rawMax, receiptMax int64
	if err := q.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(seq), 0) FROM raw_events WHERE device_id = ?`, deviceID).Scan(&rawMax); err != nil {
		return 0, err
	}
	if err := q.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(seq), 0) FROM sync_receipts WHERE device_id = ?`, deviceID).Scan(&receiptMax); err != nil {
		return 0, err
	}
	if receiptMax > rawMax {
		return receiptMax, nil
	}
	return rawMax, nil
}

func findEventByID(ctx context.Context, q rowQueryer, eventID string) (eventEvidence, bool, error) {
	var ev eventEvidence
	err := q.QueryRowContext(ctx,
		`SELECT device_id, seq, event_id, scope, kind, payload_sha256 FROM sync_receipts WHERE event_id = ?`,
		eventID).Scan(&ev.DeviceID, &ev.Seq, &ev.EventID, &ev.Scope, &ev.Kind, &ev.PayloadSHA256)
	if err == nil {
		return ev, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return eventEvidence{}, false, err
	}
	var payloadJSON string
	err = q.QueryRowContext(ctx,
		`SELECT device_id, seq, event_id, scope, kind, payload_json FROM raw_events WHERE event_id = ?`,
		eventID).Scan(&ev.DeviceID, &ev.Seq, &ev.EventID, &ev.Scope, &ev.Kind, &payloadJSON)
	if err == nil {
		ev.PayloadSHA256 = PayloadSHA256(payloadJSON)
		return ev, true, nil
	}
	if errors.Is(err, sql.ErrNoRows) {
		return eventEvidence{}, false, nil
	}
	return eventEvidence{}, false, err
}

func findEventByDeviceSeq(ctx context.Context, q rowQueryer, deviceID string, seq int64) (eventEvidence, bool, error) {
	var ev eventEvidence
	err := q.QueryRowContext(ctx,
		`SELECT device_id, seq, event_id, scope, kind, payload_sha256 FROM sync_receipts WHERE device_id = ? AND seq = ?`,
		deviceID, seq).Scan(&ev.DeviceID, &ev.Seq, &ev.EventID, &ev.Scope, &ev.Kind, &ev.PayloadSHA256)
	if err == nil {
		return ev, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return eventEvidence{}, false, err
	}
	var payloadJSON string
	err = q.QueryRowContext(ctx,
		`SELECT device_id, seq, event_id, scope, kind, payload_json FROM raw_events WHERE device_id = ? AND seq = ?`,
		deviceID, seq).Scan(&ev.DeviceID, &ev.Seq, &ev.EventID, &ev.Scope, &ev.Kind, &payloadJSON)
	if err == nil {
		ev.PayloadSHA256 = PayloadSHA256(payloadJSON)
		return ev, true, nil
	}
	if errors.Is(err, sql.ErrNoRows) {
		return eventEvidence{}, false, nil
	}
	return eventEvidence{}, false, err
}

func (s *Service) Handshake(ctx context.Context, req HandshakeRequest) (HandshakeResponse, error) {
	if strings.TrimSpace(req.DeviceID) == "" {
		return HandshakeResponse{}, fmt.Errorf("%w: device_id required", ErrInvalidRequest)
	}
	if req.LocalHeadSeq < 0 || req.KBRevision < 0 || req.LexiconTs < 0 || req.PendingOutboxCount < 0 {
		return HandshakeResponse{}, fmt.Errorf("%w: negative watermark or counter", ErrInvalidRequest)
	}
	if len(req.ReceiptChecks) > MaxReceiptChecks {
		return HandshakeResponse{}, fmt.Errorf("%w: receipt_checks exceeds max %d", ErrInvalidRequest, MaxReceiptChecks)
	}
	hubID, err := s.verifyHubID(ctx, req.ExpectedHubID)
	if err != nil {
		return HandshakeResponse{}, err
	}

	receipts := make(map[string]int64, len(req.ReceiptChecks))
	for _, chk := range req.ReceiptChecks {
		if strings.TrimSpace(chk.EventID) == "" {
			return HandshakeResponse{}, fmt.Errorf("%w: receipt_check event_id required", ErrInvalidRequest)
		}
		if strings.TrimSpace(chk.Scope) == "" {
			return HandshakeResponse{}, fmt.Errorf("%w: receipt_check scope required", ErrInvalidRequest)
		}
		if strings.TrimSpace(chk.Kind) == "" {
			return HandshakeResponse{}, fmt.Errorf("%w: receipt_check kind required", ErrInvalidRequest)
		}
		sha, ok := normalizeSHA256(chk.PayloadSHA256)
		if !ok {
			return HandshakeResponse{}, fmt.Errorf("%w: invalid receipt_check payload_sha256 for %q", ErrInvalidRequest, chk.EventID)
		}
		ev, found, err := findEventByID(ctx, s.store.DB, chk.EventID)
		if err != nil {
			return HandshakeResponse{}, err
		}
		if found && ev.Seq > 0 && ev.DeviceID == req.DeviceID && ev.Scope == chk.Scope && ev.Kind == chk.Kind && ev.PayloadSHA256 == sha {
			receipts[chk.EventID] = ev.Seq
		} else {
			receipts[chk.EventID] = 0
		}
	}

	knownSeq, err := knownSeqForDevice(ctx, s.store.DB, req.DeviceID)
	if err != nil {
		return HandshakeResponse{}, err
	}

	kbRev, err := s.store.KBRevision(ctx)
	if err != nil {
		return HandshakeResponse{}, err
	}
	var lexTs int64
	_ = s.store.DB.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(updated_at_ms), 0) FROM lexicon_entries`).Scan(&lexTs)

	var outboxUpdates int
	_ = s.store.DB.QueryRowContext(ctx,
		`SELECT COUNT(*) FROM mcp_outbox WHERE state IN ('running', 'done', 'need_decision', 'failed')`).Scan(&outboxUpdates)

	return HandshakeResponse{
		HubID:              hubID,
		NASKnownSeq:        knownSeq,
		KBRevision:         kbRev,
		NeedsPull:          kbRev > req.KBRevision || lexTs > req.LexiconTs || outboxUpdates > 0,
		LatestLexiconTs:    lexTs,
		OutboxUpdatesCount: outboxUpdates,
		Receipts:           receipts,
	}, nil
}

// Push appends events for a single device_id (single-writer append-only feed) and queues offline MCP jobs.
func (s *Service) Push(ctx context.Context, req PushRequest) (PushResponse, error) {
	if strings.TrimSpace(req.DeviceID) == "" {
		return PushResponse{}, fmt.Errorf("%w: device_id required", ErrInvalidRequest)
	}
	hubID, err := s.verifyHubID(ctx, req.ExpectedHubID)
	if err != nil {
		return PushResponse{}, err
	}

	resp := PushResponse{
		HubID:             hubID,
		ConfirmedEventIDs: make([]string, 0, len(req.Events)),
	}
	confirmedSeen := make(map[string]struct{}, len(req.Events))
	nowMs := time.Now().UnixMilli()

	err = s.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		for _, ev := range req.Events {
			if ev.DeviceID != "" && ev.DeviceID != req.DeviceID {
				return fmt.Errorf("%w: event device_id %q mismatches push device_id %q", ErrInvalidRequest, ev.DeviceID, req.DeviceID)
			}
			if ev.Seq <= 0 {
				return fmt.Errorf("%w: event seq must be positive, got %d", ErrInvalidRequest, ev.Seq)
			}
			if strings.TrimSpace(ev.EventID) == "" {
				return fmt.Errorf("%w: event_id required", ErrInvalidRequest)
			}
			if strings.TrimSpace(ev.Scope) == "" {
				return fmt.Errorf("%w: event scope required", ErrInvalidRequest)
			}
			if strings.TrimSpace(ev.Kind) == "" {
				return fmt.Errorf("%w: event kind required", ErrInvalidRequest)
			}
			evSHA := PayloadSHA256(ev.PayloadJSON)

			existingBySeq, foundBySeq, err := findEventByDeviceSeq(ctx, tx, req.DeviceID, ev.Seq)
			if err != nil {
				return err
			}
			if foundBySeq && existingBySeq.EventID != ev.EventID {
				return fmt.Errorf("%w: device %q seq %d already occupied by event %q",
					ErrEventConflict, req.DeviceID, ev.Seq, existingBySeq.EventID)
			}

			existingByID, foundByID, err := findEventByID(ctx, tx, ev.EventID)
			if err != nil {
				return err
			}
			if foundByID {
				if existingByID.DeviceID != req.DeviceID ||
					existingByID.Scope != ev.Scope ||
					existingByID.Kind != ev.Kind ||
					existingByID.PayloadSHA256 != evSHA {
					return fmt.Errorf("%w: event_id %q conflicts with existing event", ErrEventConflict, ev.EventID)
				}
				// Backfill receipt if the existing row came from a pre-receipt raw_events table.
				if _, err := tx.ExecContext(ctx, `
					INSERT OR IGNORE INTO sync_receipts(device_id, seq, event_id, scope, kind, payload_sha256)
					VALUES (?, ?, ?, ?, ?, ?)`,
					existingByID.DeviceID, existingByID.Seq, existingByID.EventID,
					existingByID.Scope, existingByID.Kind, existingByID.PayloadSHA256); err != nil {
					return err
				}
				if _, seen := confirmedSeen[ev.EventID]; !seen {
					confirmedSeen[ev.EventID] = struct{}{}
					resp.ConfirmedEventIDs = append(resp.ConfirmedEventIDs, ev.EventID)
				}
				continue
			}

			hubSeq, err := s.store.NextHubSeqTx(ctx, tx)
			if err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx, `
				INSERT INTO raw_events(device_id, seq, hub_seq, event_id, scope, kind, payload_json, created_at_ms, nas_acked)
				VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)`,
				req.DeviceID, ev.Seq, hubSeq, ev.EventID, ev.Scope, ev.Kind, ev.PayloadJSON, ev.CreatedAtMs); err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx, `
				INSERT INTO sync_receipts(device_id, seq, event_id, scope, kind, payload_sha256)
				VALUES (?, ?, ?, ?, ?, ?)`,
				req.DeviceID, ev.Seq, ev.EventID, ev.Scope, ev.Kind, evSHA); err != nil {
				return err
			}
			resp.AcceptedCount++
			if _, seen := confirmedSeen[ev.EventID]; !seen {
				confirmedSeen[ev.EventID] = struct{}{}
				resp.ConfirmedEventIDs = append(resp.ConfirmedEventIDs, ev.EventID)
			}

			applied := false
			var applyErr error
			switch ev.Kind {
			case "lexicon_fix":
				applied, applyErr = applyLexiconFixTx(ctx, tx, ev.Scope, ev.PayloadJSON, nowMs)
			case "lexicon_upsert":
				applied, applyErr = applyLexiconUpsertTx(ctx, tx, ev.Scope, ev.PayloadJSON, nowMs)
			case "card_upsert":
				applied, applyErr = applyCardUpsertTx(ctx, tx, ev.Scope, ev.PayloadJSON, hubSeq, nowMs)
			case "card_delete":
				applied, applyErr = applyCardDeleteTx(ctx, tx, ev.Scope, ev.PayloadJSON, hubSeq, nowMs)
			case "face_anchor_upsert":
				if ev.Scope != "real:family" {
					return fmt.Errorf("%w: face_anchor_upsert requires real:family scope, got %q", ErrScopeDenied, ev.Scope)
				}
				applied, applyErr = applyFaceAnchorUpsertTx(ctx, tx, ev.PayloadJSON, nowMs)
			}
			if applyErr != nil && !errors.Is(applyErr, errSkipEventPayload) {
				return applyErr
			}
			if applied {
				if _, err := s.store.BumpKBRevisionTx(ctx, tx); err != nil {
					return err
				}
			}
		}

		for _, job := range req.OutboxJobs {
			if job.JobID == "" || job.ToolName == "" {
				continue
			}
			state := job.State
			if state == "" {
				state = "queued"
			}
			created := job.CreatedAtMs
			if created == 0 {
				created = nowMs
			}
			res, err := tx.ExecContext(ctx, `
				INSERT OR IGNORE INTO mcp_outbox(job_id, tool_name, args_json, state, result_summary, created_at_ms, updated_at_ms)
				VALUES (?, ?, ?, ?, ?, ?, ?)`,
				job.JobID, job.ToolName, job.ArgsJSON, state, job.ResultSummary, created, nowMs)
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				resp.OutboxQueued++
			}
		}

		ackedSeq, err := knownSeqForDevice(ctx, tx, req.DeviceID)
		if err != nil {
			return err
		}
		resp.AckedSeq = ackedSeq

		_, err = tx.ExecContext(ctx, `
			INSERT INTO sync_cursors(peer_id, last_pulled_seq, last_pushed_seq, kb_revision, synced_at_ms)
			VALUES (?, ?, 0, (SELECT CAST(value AS INTEGER) FROM hub_meta WHERE key = 'kb_revision'), ?)
			ON CONFLICT(peer_id) DO UPDATE SET
				last_pulled_seq = MAX(sync_cursors.last_pulled_seq, excluded.last_pulled_seq),
				synced_at_ms = excluded.synced_at_ms`,
			req.DeviceID, resp.AckedSeq, nowMs)
		return err
	})
	return resp, err
}

// UpsertMemoryCard guards against stale out-of-order overwrites using (updated_at_ms, current_basis_seq).
func (s *Service) UpsertMemoryCard(ctx context.Context, card MemoryCard) (bool, error) {
	if card.CardID == "" {
		return false, errors.New("card_id required")
	}
	if card.Status == "" {
		card.Status = "current"
	}
	if card.UpdatedAtMs == 0 {
		card.UpdatedAtMs = time.Now().UnixMilli()
	}

	applied := false
	err := s.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		ok, err := upsertMemoryCardTx(ctx, tx, card)
		if err != nil || !ok {
			return err
		}
		if _, err := s.store.BumpKBRevisionTx(ctx, tx); err != nil {
			return err
		}
		applied = true
		return nil
	})
	return applied, err
}

// errSkipEventPayload marks malformed client event JSON that should be skipped without aborting the batch,
// whereas SQLite / cross-scope errors abort and roll back the transaction.
var (
	errSkipEventPayload = errors.New("skip invalid event payload")
	ErrScopeDenied      = errors.New("cross-scope mutation denied")
	ErrHubMismatch      = errors.New("sync hub_id mismatch")
	ErrEventConflict    = errors.New("sync event conflict")
	ErrInvalidRequest   = errors.New("invalid sync request")
)

func upsertMemoryCardTx(ctx context.Context, tx *sql.Tx, card MemoryCard) (bool, error) {
	if card.CardID == "" {
		return false, errors.New("card_id required")
	}
	if card.Scope == "" {
		card.Scope = "real:family"
	}
	if card.Status == "" {
		card.Status = "current"
	}
	if card.UpdatedAtMs == 0 {
		card.UpdatedAtMs = time.Now().UnixMilli()
	}
	var existingScope string
	var existingBasis, existingUpdated, existingRev int64
	err := tx.QueryRowContext(ctx,
		`SELECT scope, current_basis_seq, updated_at_ms, row_rev FROM memory_cards WHERE card_id = ?`, card.CardID).
		Scan(&existingScope, &existingBasis, &existingUpdated, &existingRev)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err == nil {
		if existingScope != "" && existingScope != card.Scope {
			return false, fmt.Errorf("%w for %s: %s -> %s", ErrScopeDenied, card.CardID, existingScope, card.Scope)
		}
		// Primary causal order: client/distiller timestamp; tie-breaker: monotonic NAS hub_seq.
		if card.UpdatedAtMs < existingUpdated {
			return false, nil
		}
		if card.UpdatedAtMs == existingUpdated && existingBasis > 0 && card.CurrentBasisSeq > 0 && card.CurrentBasisSeq < existingBasis {
			return false, nil
		}
		newRev := existingRev + 1
		_, err = tx.ExecContext(ctx, `
			UPDATE memory_cards
			SET scope = ?, kind = ?, status = ?, row_rev = ?, current_basis_seq = ?,
			    title = ?, body_text = ?, keywords_json = ?, evidence_json = ?,
			    pinned = ?, expires_at_ms = ?, updated_at_ms = ?
			WHERE card_id = ? AND scope = ?`,
			card.Scope, card.Kind, card.Status, newRev, card.CurrentBasisSeq,
			card.Title, card.BodyText, card.KeywordsJSON, card.EvidenceJSON,
			card.Pinned, card.ExpiresAtMs, card.UpdatedAtMs, card.CardID, card.Scope)
		if err != nil {
			return false, err
		}
	} else {
		_, err = tx.ExecContext(ctx, `
			INSERT INTO memory_cards(card_id, scope, kind, status, row_rev, current_basis_seq,
			    title, body_text, keywords_json, evidence_json, pinned, expires_at_ms, updated_at_ms)
			VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?)`,
			card.CardID, card.Scope, card.Kind, card.Status, card.CurrentBasisSeq,
			card.Title, card.BodyText, card.KeywordsJSON, card.EvidenceJSON,
			card.Pinned, card.ExpiresAtMs, card.UpdatedAtMs)
		if err != nil {
			return false, err
		}
	}

	// Keep FTS5 index synchronized with memory_cards (remove archived/past/withdrawn cards from FTS).
	if _, err := tx.ExecContext(ctx, `DELETE FROM memory_cards_fts WHERE card_id = ?`, card.CardID); err != nil {
		return false, err
	}
	if card.Status == "current" {
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO memory_cards_fts(card_id, scope, title, body_text, keywords_json)
			VALUES (?, ?, ?, ?, ?)`,
			card.CardID, card.Scope, card.Title, card.BodyText, card.KeywordsJSON); err != nil {
			return false, err
		}
	}
	return true, nil
}

func (s *Service) Pull(ctx context.Context, sinceRev int64, scopes []string) (PullResponse, error) {
	return s.PullWithExpectedHub(ctx, sinceRev, scopes, "")
}

func (s *Service) PullWithExpectedHub(ctx context.Context, sinceRev int64, scopes []string, expectedHubID string) (PullResponse, error) {
	if sinceRev < 0 {
		return PullResponse{}, fmt.Errorf("%w: since_rev must be non-negative", ErrInvalidRequest)
	}
	hubID, err := s.verifyHubID(ctx, expectedHubID)
	if err != nil {
		return PullResponse{}, err
	}
	kbRev, err := s.store.KBRevision(ctx)
	if err != nil {
		return PullResponse{}, err
	}
	resp := PullResponse{
		HubID:           hubID,
		KBRevision:      kbRev,
		MemoryCards:     []MemoryCard{},
		LexiconEntries:  []LexiconEntry{},
		FaceAnchors:     []FaceAnchor{},
		MCPToolsCatalog: []MCPTool{},
		MCPOutbox:       []MCPOutboxJob{},
	}

	if kbRev > sinceRev || sinceRev == 0 {
		query := `SELECT card_id, scope, kind, status, row_rev, current_basis_seq, title, body_text,
			keywords_json, evidence_json, pinned, expires_at_ms, updated_at_ms FROM memory_cards`
		var args []any
		if len(scopes) > 0 {
			placeholders := make([]string, len(scopes))
			for i, sc := range scopes {
				placeholders[i] = "?"
				args = append(args, sc)
			}
			query += " WHERE scope IN (" + strings.Join(placeholders, ",") + ")"
		}
		query += " ORDER BY updated_at_ms DESC"
		rows, err := s.store.DB.QueryContext(ctx, query, args...)
		if err != nil {
			return PullResponse{}, err
		}
		for rows.Next() {
			var c MemoryCard
			if err := rows.Scan(&c.CardID, &c.Scope, &c.Kind, &c.Status, &c.RowRev, &c.CurrentBasisSeq,
				&c.Title, &c.BodyText, &c.KeywordsJSON, &c.EvidenceJSON, &c.Pinned, &c.ExpiresAtMs, &c.UpdatedAtMs); err != nil {
				rows.Close()
				return PullResponse{}, err
			}
			resp.MemoryCards = append(resp.MemoryCards, c)
		}
		rows.Close()
	}

	// Lexicon (scoped like memory cards so private couple terms never leak)
	lexQuery := `SELECT term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms
		FROM lexicon_entries`
	var lexArgs []any
	if len(scopes) > 0 {
		placeholders := make([]string, len(scopes))
		for i, sc := range scopes {
			placeholders[i] = "?"
			lexArgs = append(lexArgs, sc)
		}
		lexQuery += " WHERE scope IN (" + strings.Join(placeholders, ",") + ")"
	}
	lexQuery += " ORDER BY hit_count DESC"
	lexRows, err := s.store.DB.QueryContext(ctx, lexQuery, lexArgs...)
	if err != nil {
		return PullResponse{}, err
	}
	for lexRows.Next() {
		var l LexiconEntry
		if err := lexRows.Scan(&l.Term, &l.Scope, &l.Category, &l.PinyinNorm, &l.WrongAliases, &l.LogitBoost, &l.HitCount, &l.UpdatedAtMs); err != nil {
			lexRows.Close()
			return PullResponse{}, err
		}
		resp.LexiconEntries = append(resp.LexiconEntries, l)
	}
	lexRows.Close()

	// Face anchors belong to real:family; only return them when scopes is empty or includes real:family.
	includeFaces := len(scopes) == 0
	for _, sc := range scopes {
		if sc == "real:family" {
			includeFaces = true
			break
		}
	}
	if includeFaces {
		faceRows, err := s.store.DB.QueryContext(ctx, `
			SELECT anchor_id, person_id, display_name, age_stage_tag, embedding_f32, created_at_ms, active
			FROM face_anchors ORDER BY created_at_ms DESC`)
		if err != nil {
			return PullResponse{}, err
		}
		for faceRows.Next() {
			var f FaceAnchor
			if err := faceRows.Scan(&f.AnchorID, &f.PersonID, &f.DisplayName, &f.AgeStageTag, &f.EmbeddingF32, &f.CreatedAtMs, &f.Active); err != nil {
				faceRows.Close()
				return PullResponse{}, err
			}
			resp.FaceAnchors = append(resp.FaceAnchors, f)
		}
		faceRows.Close()
	}

	// MCP tools catalog (including enabled=0 tombstones so phones drop disabled tools)
	toolRows, err := s.store.DB.QueryContext(ctx, `
		SELECT tool_name, server_id, delivery_mode, description, input_schema_json, embedding_f32, enabled
		FROM mcp_tools_catalog ORDER BY tool_name`)
	if err != nil {
		return PullResponse{}, err
	}
	for toolRows.Next() {
		var t MCPTool
		if err := toolRows.Scan(&t.ToolName, &t.ServerID, &t.DeliveryMode, &t.Description, &t.InputSchemaJSON, &t.EmbeddingF32, &t.Enabled); err != nil {
			toolRows.Close()
			return PullResponse{}, err
		}
		resp.MCPToolsCatalog = append(resp.MCPToolsCatalog, t)
	}
	toolRows.Close()

	// MCP outbox status receipts
	jobRows, err := s.store.DB.QueryContext(ctx, `
		SELECT job_id, tool_name, args_json, state, result_summary, session_key, created_at_ms, updated_at_ms
		FROM mcp_outbox ORDER BY updated_at_ms DESC LIMIT 200`)
	if err != nil {
		return PullResponse{}, err
	}
	for jobRows.Next() {
		var j MCPOutboxJob
		if err := jobRows.Scan(&j.JobID, &j.ToolName, &j.ArgsJSON, &j.State, &j.ResultSummary, &j.SessionKey, &j.CreatedAtMs, &j.UpdatedAtMs); err != nil {
			jobRows.Close()
			return PullResponse{}, err
		}
		resp.MCPOutbox = append(resp.MCPOutbox, j)
	}
	jobRows.Close()

	return resp, nil
}

// TrimAckedRawEvents deletes acked L0 raw_events older than cutoffMs (e.g. 14 days),
// preserving delivery receipts in sync_receipts so expired events can still be claimed.
func (s *Service) TrimAckedRawEvents(ctx context.Context, cutoffMs int64) (int64, error) {
	var deleted int64
	err := s.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		rows, err := tx.QueryContext(ctx, `
			SELECT r.device_id, r.seq, r.event_id, r.scope, r.kind, r.payload_json
			FROM raw_events r
			LEFT JOIN sync_receipts sr ON sr.event_id = r.event_id
			WHERE r.nas_acked = 1 AND r.created_at_ms < ? AND sr.event_id IS NULL`, cutoffMs)
		if err != nil {
			return err
		}
		var backfill []eventEvidence
		for rows.Next() {
			var ev eventEvidence
			var payloadJSON string
			if err := rows.Scan(&ev.DeviceID, &ev.Seq, &ev.EventID, &ev.Scope, &ev.Kind, &payloadJSON); err != nil {
				rows.Close()
				return err
			}
			ev.PayloadSHA256 = PayloadSHA256(payloadJSON)
			backfill = append(backfill, ev)
		}
		if err := rows.Close(); err != nil {
			return err
		}
		for _, ev := range backfill {
			if _, err := tx.ExecContext(ctx, `
				INSERT OR IGNORE INTO sync_receipts(device_id, seq, event_id, scope, kind, payload_sha256)
				VALUES (?, ?, ?, ?, ?, ?)`,
				ev.DeviceID, ev.Seq, ev.EventID, ev.Scope, ev.Kind, ev.PayloadSHA256); err != nil {
				return err
			}
		}

		res, err := tx.ExecContext(ctx, `DELETE FROM raw_events WHERE nas_acked = 1 AND created_at_ms < ?`, cutoffMs)
		if err != nil {
			return err
		}
		deleted, err = res.RowsAffected()
		return err
	})
	return deleted, err
}

// applyLexiconFixTx merges Layer 3 manual ASR corrections into shared lexicon_entries.
func applyLexiconFixTx(ctx context.Context, tx *sql.Tx, scope, payloadJSON string, nowMs int64) (bool, error) {
	var p struct {
		WrongTerm   string `json:"wrong_term"`
		CorrectTerm string `json:"correct_term"`
		PinyinNorm  string `json:"pinyin_norm"`
	}
	if err := json.Unmarshal([]byte(payloadJSON), &p); err != nil || p.CorrectTerm == "" {
		return false, errSkipEventPayload
	}
	if scope == "" {
		scope = "real:family"
	}
	var existingScope, rawAliases string
	var boost float64
	err := tx.QueryRowContext(ctx,
		`SELECT scope, wrong_aliases, logit_boost FROM lexicon_entries WHERE term = ?`, p.CorrectTerm).
		Scan(&existingScope, &rawAliases, &boost)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err == nil && existingScope != "" && existingScope != scope {
		return false, fmt.Errorf("%w for lexicon_fix %s: %s -> %s", ErrScopeDenied, p.CorrectTerm, existingScope, scope)
	}
	var aliases []string
	if err == nil {
		_ = json.Unmarshal([]byte(rawAliases), &aliases)
		boost += 0.25
		if boost > 3.5 {
			boost = 3.5
		}
	} else {
		boost = 2.2
	}
	if p.WrongTerm != "" && p.WrongTerm != p.CorrectTerm {
		found := false
		for _, a := range aliases {
			if a == p.WrongTerm {
				found = true
				break
			}
		}
		if !found {
			aliases = append(aliases, p.WrongTerm)
		}
	}
	aliasesBytes, _ := json.Marshal(aliases)
	_, err = tx.ExecContext(ctx, `
		INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
		VALUES (?, ?, 'custom', ?, ?, ?, 1, ?)
		ON CONFLICT(term) DO UPDATE SET
			pinyin_norm = CASE WHEN excluded.pinyin_norm != '' THEN excluded.pinyin_norm ELSE lexicon_entries.pinyin_norm END,
			wrong_aliases = excluded.wrong_aliases,
			logit_boost = excluded.logit_boost,
			hit_count = lexicon_entries.hit_count + 1,
			updated_at_ms = MAX(lexicon_entries.updated_at_ms, excluded.updated_at_ms)
		WHERE lexicon_entries.scope = excluded.scope`,
		p.CorrectTerm, scope, p.PinyinNorm, string(aliasesBytes), boost, nowMs)
	if err != nil {
		return false, err
	}
	return true, nil
}

func applyLexiconUpsertTx(ctx context.Context, tx *sql.Tx, scope, payloadJSON string, nowMs int64) (bool, error) {
	var p struct {
		Term         string          `json:"term"`
		Category     string          `json:"category"`
		PinyinNorm   string          `json:"pinyin_norm"`
		WrongAliases json.RawMessage `json:"wrong_aliases"`
		LogitBoost   float64         `json:"logit_boost"`
		UpdatedAtMs  int64           `json:"updated_at_ms"`
	}
	if err := json.Unmarshal([]byte(payloadJSON), &p); err != nil || p.Term == "" || p.PinyinNorm == "" {
		return false, errSkipEventPayload
	}
	if scope == "" {
		scope = "real:family"
	}
	var existingScope string
	if err := tx.QueryRowContext(ctx, `SELECT scope FROM lexicon_entries WHERE term = ?`, p.Term).Scan(&existingScope); err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	} else if err == nil && existingScope != "" && existingScope != scope {
		return false, fmt.Errorf("%w for lexicon_upsert %s: %s -> %s", ErrScopeDenied, p.Term, existingScope, scope)
	}
	cat := p.Category
	if cat == "" {
		cat = "custom"
	}
	aliasesJSON := "[]"
	if len(p.WrongAliases) > 0 {
		var arr []string
		if json.Unmarshal(p.WrongAliases, &arr) == nil {
			b, _ := json.Marshal(arr)
			aliasesJSON = string(b)
		} else {
			var s string
			if json.Unmarshal(p.WrongAliases, &s) == nil && s != "" {
				aliasesJSON = s
			}
		}
	}
	boost := p.LogitBoost
	if boost <= 0 {
		boost = 2.0
	}
	ts := p.UpdatedAtMs
	if ts == 0 {
		ts = nowMs
	}
	res, err := tx.ExecContext(ctx, `
		INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
		VALUES (?, ?, ?, ?, ?, ?, 1, ?)
		ON CONFLICT(term) DO UPDATE SET
			category = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.category ELSE lexicon_entries.category END,
			pinyin_norm = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.pinyin_norm ELSE lexicon_entries.pinyin_norm END,
			wrong_aliases = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.wrong_aliases ELSE lexicon_entries.wrong_aliases END,
			logit_boost = MAX(lexicon_entries.logit_boost, excluded.logit_boost),
			hit_count = lexicon_entries.hit_count + 1,
			updated_at_ms = MAX(lexicon_entries.updated_at_ms, excluded.updated_at_ms)
		WHERE lexicon_entries.scope = excluded.scope`,
		p.Term, scope, cat, p.PinyinNorm, aliasesJSON, boost, ts)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

func applyCardUpsertTx(ctx context.Context, tx *sql.Tx, scope, payloadJSON string, hubSeq, nowMs int64) (bool, error) {
	var raw struct {
		CardID       string          `json:"card_id"`
		Kind         string          `json:"kind"`
		Status       string          `json:"status"`
		Title        string          `json:"title"`
		BodyText     string          `json:"body_text"`
		KeywordsJSON string          `json:"keywords_json"`
		Keywords     []string        `json:"keywords"`
		EvidenceJSON string          `json:"evidence_json"`
		Evidence     json.RawMessage `json:"evidence"`
		Pinned       any             `json:"pinned"`
		ExpiresAtMs  *int64          `json:"expires_at_ms"`
		UpdatedAtMs  int64           `json:"updated_at_ms"`
	}
	if err := json.Unmarshal([]byte(payloadJSON), &raw); err != nil || raw.CardID == "" {
		return false, errSkipEventPayload
	}
	effScope := scope
	if effScope == "" {
		effScope = "real:family"
	}
	kind := raw.Kind
	if kind == "" {
		kind = "fact"
	}
	kwJSON := raw.KeywordsJSON
	if kwJSON == "" {
		if len(raw.Keywords) > 0 {
			b, _ := json.Marshal(raw.Keywords)
			kwJSON = string(b)
		} else {
			kwJSON = "[]"
		}
	}
	evJSON := raw.EvidenceJSON
	if evJSON == "" {
		if len(raw.Evidence) > 0 && string(raw.Evidence) != "null" {
			evJSON = string(raw.Evidence)
		} else {
			evJSON = "[]"
		}
	}
	pinned := 0
	switch v := raw.Pinned.(type) {
	case bool:
		if v {
			pinned = 1
		}
	case float64:
		if v != 0 {
			pinned = 1
		}
	}
	ts := raw.UpdatedAtMs
	if ts == 0 {
		ts = nowMs
	}
	return upsertMemoryCardTx(ctx, tx, MemoryCard{
		CardID:          raw.CardID,
		Scope:           effScope,
		Kind:            kind,
		Status:          raw.Status,
		CurrentBasisSeq: hubSeq,
		Title:           raw.Title,
		BodyText:        raw.BodyText,
		KeywordsJSON:    kwJSON,
		EvidenceJSON:    evJSON,
		Pinned:          pinned,
		ExpiresAtMs:     raw.ExpiresAtMs,
		UpdatedAtMs:     ts,
	})
}

func applyCardDeleteTx(ctx context.Context, tx *sql.Tx, scope, payloadJSON string, hubSeq, nowMs int64) (bool, error) {
	var p struct {
		CardID      string `json:"card_id"`
		UpdatedAtMs int64  `json:"updated_at_ms"`
	}
	if err := json.Unmarshal([]byte(payloadJSON), &p); err != nil || p.CardID == "" {
		return false, errSkipEventPayload
	}
	ts := p.UpdatedAtMs
	if ts == 0 {
		ts = nowMs
	}
	var existingScope string
	var existingUpdated int64
	err := tx.QueryRowContext(ctx,
		`SELECT scope, updated_at_ms FROM memory_cards WHERE card_id = ?`, p.CardID).
		Scan(&existingScope, &existingUpdated)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if scope != "" && existingScope != scope {
		return false, fmt.Errorf("%w for card_delete %s: %s vs %s", ErrScopeDenied, p.CardID, existingScope, scope)
	}
	if ts < existingUpdated {
		return false, nil
	}
	res, err := tx.ExecContext(ctx, `
		UPDATE memory_cards
		SET status = 'archived', row_rev = row_rev + 1, current_basis_seq = ?, updated_at_ms = ?
		WHERE card_id = ? AND scope = ?`,
		hubSeq, ts, p.CardID, existingScope)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return false, nil
	}
	if _, err := tx.ExecContext(ctx, `DELETE FROM memory_cards_fts WHERE card_id = ?`, p.CardID); err != nil {
		return false, err
	}
	return true, nil
}

func applyFaceAnchorUpsertTx(ctx context.Context, tx *sql.Tx, payloadJSON string, nowMs int64) (bool, error) {
	var p struct {
		AnchorID        string  `json:"anchor_id"`
		PersonID        string  `json:"person_id"`
		DisplayName     string  `json:"display_name"`
		AgeStageTag     *string `json:"age_stage_tag,omitempty"`
		EmbeddingF32B64 string  `json:"embedding_f32_b64"`
		CreatedAtMs     int64   `json:"created_at_ms"`
		Active          *int    `json:"active"`
	}
	if err := json.Unmarshal([]byte(payloadJSON), &p); err != nil || p.AnchorID == "" || p.PersonID == "" {
		return false, errSkipEventPayload
	}
	raw, err := base64.StdEncoding.DecodeString(p.EmbeddingF32B64)
	if err != nil || len(raw) != 512*4 {
		return false, errSkipEventPayload
	}
	ts := p.CreatedAtMs
	if ts == 0 {
		ts = nowMs
	}
	active := 1
	if p.Active != nil {
		if *p.Active == 0 {
			active = 0
		}
	}
	_, err = tx.ExecContext(ctx, `
		INSERT INTO face_anchors(anchor_id, person_id, display_name, age_stage_tag, embedding_f32, created_at_ms, active)
		VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(anchor_id) DO UPDATE SET
			display_name = excluded.display_name,
			age_stage_tag = excluded.age_stage_tag,
			embedding_f32 = excluded.embedding_f32,
			active = excluded.active`,
		p.AnchorID, p.PersonID, p.DisplayName, p.AgeStageTag, raw, ts, active)
	if err != nil {
		return false, err
	}
	return true, nil
}

