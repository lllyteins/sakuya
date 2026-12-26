package syncfeed

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/familypocket/nas-hub/internal/storage"
)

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

type HandshakeRequest struct {
	DeviceID               string `json:"device_id"`
	LocalHeadSeq           int64  `json:"local_head_seq"`
	KBRevision             int64  `json:"kb_revision"`
	LexiconTs              int64  `json:"lexicon_ts"`
	VoicepacksManifestHash string `json:"voicepacks_manifest_hash"`
	PendingOutboxCount     int    `json:"pending_outbox_count"`
}

type HandshakeResponse struct {
	NASKnownSeq        int64 `json:"nas_known_seq"`
	KBRevision         int64 `json:"kb_revision"`
	NeedsPull          bool  `json:"needs_pull"`
	LatestLexiconTs    int64 `json:"latest_lexicon_ts"`
	OutboxUpdatesCount int   `json:"outbox_updates_count"`
}

type PushRequest struct {
	DeviceID   string         `json:"device_id"`
	Events     []RawEvent     `json:"events"`
	OutboxJobs []MCPOutboxJob `json:"outbox_jobs,omitempty"`
}

type PushResponse struct {
	AckedSeq      int64 `json:"acked_seq"`
	AcceptedCount int   `json:"accepted_count"`
	OutboxQueued  int   `json:"outbox_queued"`
}

type PullResponse struct {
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

func (s *Service) Handshake(ctx context.Context, req HandshakeRequest) (HandshakeResponse, error) {
	if req.DeviceID == "" {
		return HandshakeResponse{}, errors.New("device_id required")
	}
	var knownSeq int64
	_ = s.store.DB.QueryRowContext(ctx,
		`SELECT COALESCE(MAX(seq), 0) FROM raw_events WHERE device_id = ?`, req.DeviceID).Scan(&knownSeq)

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
		NASKnownSeq:        knownSeq,
		KBRevision:         kbRev,
		NeedsPull:          kbRev > req.KBRevision || lexTs > req.LexiconTs || outboxUpdates > 0,
		LatestLexiconTs:    lexTs,
		OutboxUpdatesCount: outboxUpdates,
	}, nil
}

// Push appends events for a single device_id (single-writer append-only feed) and queues offline MCP jobs.
func (s *Service) Push(ctx context.Context, req PushRequest) (PushResponse, error) {
	if req.DeviceID == "" {
		return PushResponse{}, errors.New("device_id required")
	}
	var resp PushResponse
	nowMs := time.Now().UnixMilli()

	err := s.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		for _, ev := range req.Events {
			if ev.DeviceID != "" && ev.DeviceID != req.DeviceID {
				return fmt.Errorf("event device_id %q mismatches push device_id %q", ev.DeviceID, req.DeviceID)
			}
			if ev.Seq <= 0 {
				return fmt.Errorf("event seq must be positive, got %d", ev.Seq)
			}
			res, err := tx.ExecContext(ctx, `
				INSERT OR IGNORE INTO raw_events(device_id, seq, hub_seq, event_id, scope, kind, payload_json, created_at_ms, nas_acked)
				VALUES (?, ?, 0, ?, ?, ?, ?, ?, 1)`,
				req.DeviceID, ev.Seq, ev.EventID, ev.Scope, ev.Kind, ev.PayloadJSON, ev.CreatedAtMs)
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				hubSeq, err := s.store.NextHubSeqTx(ctx, tx)
				if err != nil {
					return err
				}
				if _, err := tx.ExecContext(ctx, `UPDATE raw_events SET hub_seq = ? WHERE device_id = ? AND seq = ?`,
					hubSeq, req.DeviceID, ev.Seq); err != nil {
					return err
				}
				resp.AcceptedCount++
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

		if err := tx.QueryRowContext(ctx,
			`SELECT COALESCE(MAX(seq), 0) FROM raw_events WHERE device_id = ?`, req.DeviceID).Scan(&resp.AckedSeq); err != nil {
			return err
		}

		_, err := tx.ExecContext(ctx, `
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
	kbRev, err := s.store.KBRevision(ctx)
	if err != nil {
		return PullResponse{}, err
	}
	resp := PullResponse{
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

// TrimAckedRawEvents deletes acked L0 raw_events older than cutoffMs (e.g. 14 days).
func (s *Service) TrimAckedRawEvents(ctx context.Context, cutoffMs int64) (int64, error) {
	var deleted int64
	err := s.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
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

