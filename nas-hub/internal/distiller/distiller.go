package distiller

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

type Evidence struct {
	EventID  string `json:"event_id"`
	Quote    string `json:"quote"`
	SaidAtMs int64  `json:"said_at_ms"`
}

type DistilledCard struct {
	CardID          string     `json:"card_id"`
	Kind            string     `json:"kind"`
	Status          string     `json:"status"`
	CurrentBasisSeq int64      `json:"current_basis_seq"`
	Title           string     `json:"title"`
	BodyText        string     `json:"body_text"`
	Keywords        []string   `json:"keywords"`
	Evidence        []Evidence `json:"evidence"`
	Pinned          bool       `json:"pinned"`
	ExpiresAtMs     *int64     `json:"expires_at_ms,omitempty"`
}

type DistilledLexicon struct {
	Term         string   `json:"term"`
	Category     string   `json:"category"`
	PinyinNorm   string   `json:"pinyin_norm"`
	WrongAliases []string `json:"wrong_aliases"`
}

type DistillOutput struct {
	Cards   []DistilledCard    `json:"cards"`
	Lexicon []DistilledLexicon `json:"lexicon"`
}

type Distiller struct {
	store  *storage.Store
	feed   *syncfeed.Service
	cfg    config.DeepSeekConfig
	client *http.Client
}

func New(store *storage.Store, feed *syncfeed.Service, cfg config.DeepSeekConfig, client *http.Client) *Distiller {
	if client == nil {
		client = &http.Client{Timeout: 90 * time.Second}
	}
	return &Distiller{store: store, feed: feed, cfg: cfg, client: client}
}

// ExpirePastCards transitions expired TTL cards from current to past.
func (d *Distiller) ExpirePastCards(ctx context.Context, nowMs int64) (int64, error) {
	var affected int64
	err := d.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		res, err := tx.ExecContext(ctx, `
			UPDATE memory_cards
			SET status = 'past', row_rev = row_rev + 1, updated_at_ms = ?
			WHERE status = 'current' AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?`,
			nowMs, nowMs)
		if err != nil {
			return err
		}
		affected, err = res.RowsAffected()
		if err != nil {
			return err
		}
		if affected > 0 {
			if _, err := tx.ExecContext(ctx, `
				DELETE FROM memory_cards_fts
				WHERE card_id IN (SELECT card_id FROM memory_cards WHERE status != 'current')`); err != nil {
				return err
			}
			_, err = d.store.BumpKBRevisionTx(ctx, tx)
		}
		return err
	})
	return affected, err
}

const distillBatchSize = 50

// DistillScope distills raw_events in [sinceMs, nowMs] for a given scope via DeepSeek API,
// batching at most 50 events per call, binding current_basis_seq to NAS monotonic hub_seq (Spec-5),
// and enforcing 09s verbatim quote evidence validation before persisting any card.
func (d *Distiller) DistillScope(ctx context.Context, scope string, sinceMs, nowMs int64) (appliedCards int, rejectedCards int, lexAdded int, err error) {
	rows, err := d.store.DB.QueryContext(ctx, `
		SELECT device_id, seq, hub_seq, event_id, scope, kind, payload_json, created_at_ms
		FROM raw_events
		WHERE scope = ? AND created_at_ms >= ? AND created_at_ms <= ?
		  AND kind NOT IN ('card_upsert', 'card_delete', 'lexicon_upsert', 'lexicon_fix', 'face_anchor_upsert')
		ORDER BY created_at_ms ASC, hub_seq ASC`, scope, sinceMs, nowMs)
	if err != nil {
		return 0, 0, 0, err
	}
	var events []syncfeed.RawEvent
	for rows.Next() {
		var ev syncfeed.RawEvent
		if err := rows.Scan(&ev.DeviceID, &ev.Seq, &ev.HubSeq, &ev.EventID, &ev.Scope, &ev.Kind, &ev.PayloadJSON, &ev.CreatedAtMs); err != nil {
			rows.Close()
			return 0, 0, 0, err
		}
		events = append(events, ev)
	}
	rows.Close()

	if len(events) == 0 {
		return 0, 0, 0, nil
	}

	for start := 0; start < len(events); start += distillBatchSize {
		end := start + distillBatchSize
		if end > len(events) {
			end = len(events)
		}
		batch := events[start:end]
		eventMap := make(map[string]syncfeed.RawEvent, len(batch))
		var maxBasisSeq int64
		for _, ev := range batch {
			eventMap[ev.EventID] = ev
			basis := ev.HubSeq
			if basis <= 0 {
				basis = ev.Seq
			}
			if basis > maxBasisSeq {
				maxBasisSeq = basis
			}
		}

		out, err := d.callDeepSeek(ctx, scope, batch)
		if err != nil {
			return appliedCards, rejectedCards, lexAdded, err
		}

		for _, c := range out.Cards {
			if !validateEvidence(c.Evidence, eventMap) {
				rejectedCards++
				continue
			}
			// Never trust the LLM-provided current_basis_seq: derive it strictly from
			// the NAS-assigned hub_seq of the evidence events it cites (Spec-5).
			basisSeq := evidenceMaxBasisSeq(c.Evidence, eventMap)
			if basisSeq <= 0 {
				basisSeq = maxBasisSeq
			}
			kwBytes, _ := json.Marshal(c.Keywords)
			evBytes, _ := json.Marshal(c.Evidence)
			pinned := 0
			if c.Pinned {
				pinned = 1
			}
			applied, err := d.feed.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
				CardID:          c.CardID,
				Scope:           scope,
				Kind:            c.Kind,
				Status:          c.Status,
				CurrentBasisSeq: basisSeq,
				Title:           c.Title,
				BodyText:        c.BodyText,
				KeywordsJSON:    string(kwBytes),
				EvidenceJSON:    string(evBytes),
				Pinned:          pinned,
				ExpiresAtMs:     c.ExpiresAtMs,
				UpdatedAtMs:     nowMs,
			})
			if err != nil {
				return appliedCards, rejectedCards, lexAdded, err
			}
			if applied {
				appliedCards++
			}
		}

		if len(out.Lexicon) > 0 {
			err = d.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
				for _, l := range out.Lexicon {
					if l.Term == "" || l.PinyinNorm == "" {
						continue
					}
					cat := l.Category
					if cat == "" {
						cat = "custom"
					}
					aliasesBytes, _ := json.Marshal(l.WrongAliases)
					_, err := tx.ExecContext(ctx, `
						INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
						VALUES (?, ?, ?, ?, ?, 2.0, 1, ?)
						ON CONFLICT(term) DO UPDATE SET
							hit_count = lexicon_entries.hit_count + 1,
							updated_at_ms = excluded.updated_at_ms`,
						l.Term, scope, cat, l.PinyinNorm, string(aliasesBytes), nowMs)
					if err != nil {
						return err
					}
					lexAdded++
				}
				return nil
			})
			if err != nil {
				return appliedCards, rejectedCards, lexAdded, err
			}
		}
	}

	return appliedCards, rejectedCards, lexAdded, nil
}

// evidenceMaxBasisSeq returns the highest NAS hub_seq among events actually cited
// by a card's evidence (falling back to device seq for legacy rows without hub_seq).
func evidenceMaxBasisSeq(evidence []Evidence, events map[string]syncfeed.RawEvent) int64 {
	var max int64
	for _, ev := range evidence {
		src, ok := events[ev.EventID]
		if !ok {
			continue
		}
		basis := src.HubSeq
		if basis <= 0 {
			basis = src.Seq
		}
		if basis > max {
			max = basis
		}
	}
	return max
}

// validateEvidence enforces the 09s invariant: every card must cite at least one
// verbatim quote that actually appears in the referenced source event (checking both
// raw payload_json and unescaped decoded JSON string values so \n or \" never false-fail).
func validateEvidence(evidence []Evidence, events map[string]syncfeed.RawEvent) bool {
	if len(evidence) == 0 {
		return false
	}
	for _, ev := range evidence {
		q := strings.TrimSpace(ev.Quote)
		if q == "" {
			return false
		}
		src, ok := events[ev.EventID]
		if !ok {
			return false
		}
		if !payloadContainsQuote(src.PayloadJSON, q) {
			return false
		}
	}
	return true
}

func payloadContainsQuote(payloadJSON, quote string) bool {
	if strings.Contains(payloadJSON, quote) {
		return true
	}
	var parsed any
	if err := json.Unmarshal([]byte(payloadJSON), &parsed); err != nil {
		return false
	}
	return jsonValueContains(parsed, quote)
}

func jsonValueContains(v any, quote string) bool {
	switch x := v.(type) {
	case string:
		return strings.Contains(x, quote)
	case map[string]any:
		for _, child := range x {
			if jsonValueContains(child, quote) {
				return true
			}
		}
	case []any:
		for _, child := range x {
			if jsonValueContains(child, quote) {
				return true
			}
		}
	}
	return false
}

func (d *Distiller) callDeepSeek(ctx context.Context, scope string, events []syncfeed.RawEvent) (DistillOutput, error) {
	eventsJSON, _ := json.Marshal(events)
	sysPrompt := `You are the FamilyPocket nightly 09s memory distiller.
Return strictly JSON matching {"cards":[...],"lexicon":[...]}.
Every card MUST include "evidence":[{"event_id":"...","quote":"...","said_at_ms":0}] where "quote" is an EXACT verbatim substring of the source event payload_json.
Set "expires_at_ms" for short-lived items (pickup codes, one-off errands).`

	payload := map[string]any{
		"model":      d.cfg.DistillModel,
		"max_tokens": 2048,
		"system":     sysPrompt,
		"messages": []map[string]string{
			{"role": "user", "content": fmt.Sprintf("scope=%s\nevents=%s", scope, string(eventsJSON))},
		},
	}
	body, _ := json.Marshal(payload)

	endpoint := strings.TrimRight(d.cfg.BaseURL, "/") + "/v1/messages"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return DistillOutput{}, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("x-api-key", d.cfg.APIKey)
	req.Header.Set("anthropic-version", "2023-06-01")

	resp, err := d.client.Do(req)
	if err != nil {
		return DistillOutput{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return DistillOutput{}, fmt.Errorf("deepseek status %d: %s", resp.StatusCode, string(msg))
	}

	var anthropicResp struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Usage struct {
			InputTokens  int64 `json:"input_tokens"`
			OutputTokens int64 `json:"output_tokens"`
		} `json:"usage"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&anthropicResp); err != nil {
		return DistillOutput{}, err
	}
	if anthropicResp.Usage.InputTokens > 0 || anthropicResp.Usage.OutputTokens > 0 {
		cost := (float64(anthropicResp.Usage.InputTokens)*0.14 + float64(anthropicResp.Usage.OutputTokens)*0.28) / 1_000_000.0
		_ = d.store.WithWriteTx(ctx, func(tx *sql.Tx) error {
			_, err := tx.ExecContext(ctx, `
				INSERT INTO billing_logs(model, input_tokens, output_tokens, cost_usd, created_at_ms)
				VALUES (?, ?, ?, ?, ?)`,
				d.cfg.DistillModel, anthropicResp.Usage.InputTokens, anthropicResp.Usage.OutputTokens, cost, time.Now().UnixMilli())
			return err
		})
	}
	var rawText string
	for _, blk := range anthropicResp.Content {
		if blk.Type == "text" {
			rawText += blk.Text
		}
	}
	rawText = strings.TrimSpace(rawText)
	rawText = strings.TrimPrefix(rawText, "```json")
	rawText = strings.TrimPrefix(rawText, "```")
	rawText = strings.TrimSuffix(rawText, "```")
	rawText = strings.TrimSpace(rawText)

	var out DistillOutput
	if err := json.Unmarshal([]byte(rawText), &out); err != nil {
		return DistillOutput{}, fmt.Errorf("parse distiller json: %w", err)
	}
	return out, nil
}
