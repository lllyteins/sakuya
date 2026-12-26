package syncfeed_test

import (
	"context"
	"database/sql"
	"encoding/base64"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func openTestService(t *testing.T) (*storage.Store, *syncfeed.Service) {
	t.Helper()
	store, err := storage.Open(filepath.Join(t.TempDir(), "hub.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store, syncfeed.NewService(store)
}

func TestDualDeviceConcurrentPush(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()

	var wg sync.WaitGroup
	errCh := make(chan error, 2)
	for _, dev := range []string{"dev_husband", "dev_wife"} {
		dev := dev
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := int64(1); i <= 25; i++ {
				resp, err := svc.Push(ctx, syncfeed.PushRequest{
					DeviceID: dev,
					Events: []syncfeed.RawEvent{{
						DeviceID:    dev,
						Seq:         i,
						EventID:     fmt.Sprintf("%s-ev-%d", dev, i),
						Scope:       "real:family",
						Kind:        "voice_note",
						PayloadJSON: fmt.Sprintf(`{"text":"note %d from %s"}`, i, dev),
						CreatedAtMs: time.Now().UnixMilli(),
					}},
				})
				if err != nil {
					errCh <- err
					return
				}
				if resp.AckedSeq != i {
					errCh <- fmt.Errorf("%s expected acked_seq %d got %d", dev, i, resp.AckedSeq)
					return
				}
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("concurrent push error: %v", err)
	}

	var total int
	if err := store.DB.QueryRow(`SELECT COUNT(*) FROM raw_events`).Scan(&total); err != nil {
		t.Fatal(err)
	}
	if total != 50 {
		t.Fatalf("expected 50 events, got %d", total)
	}
}

func TestOldBasisSeqAntiOverwrite(t *testing.T) {
	_, svc := openTestService(t)
	ctx := context.Background()

	applied, err := svc.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
		CardID:          "card-diaper",
		Scope:           "real:family",
		Kind:            "fact",
		Status:          "current",
		CurrentBasisSeq: 100,
		Title:           "Diaper Size",
		BodyText:        "Switched to S size",
		KeywordsJSON:    `["diaper","S"]`,
		EvidenceJSON:    `[{"event_id":"e100","quote":"Switched to S size","said_at_ms":1000}]`,
		UpdatedAtMs:     1000,
	})
	if err != nil || !applied {
		t.Fatalf("expected initial upsert applied=true, err=%v", err)
	}

	// Stale late-arriving event with lower basis_seq must NOT overwrite.
	applied, err = svc.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
		CardID:          "card-diaper",
		Scope:           "real:family",
		Kind:            "fact",
		Status:          "current",
		CurrentBasisSeq: 42,
		Title:           "Diaper Size",
		BodyText:        "Still NB size",
		KeywordsJSON:    `["diaper","NB"]`,
		EvidenceJSON:    `[{"event_id":"e42","quote":"Still NB size","said_at_ms":500}]`,
		UpdatedAtMs:     1000,
	})
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if applied {
		t.Fatalf("expected stale basis_seq update to be rejected")
	}

	pull, err := svc.Pull(ctx, 0, []string{"real:family"})
	if err != nil {
		t.Fatal(err)
	}
	if len(pull.MemoryCards) != 1 || pull.MemoryCards[0].BodyText != "Switched to S size" || pull.MemoryCards[0].RowRev != 1 {
		t.Fatalf("card was unexpectedly modified: %+v", pull.MemoryCards)
	}
}

func TestPullLexiconRespectsScopes(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()

	err := store.WithWriteTx(ctx, func(tx *sql.Tx) error {
		for _, row := range []struct {
			term, scope string
		}{
			{"伊可新", "real:family"},
			{"私人暗号", "real:wife"},
			{"工作术语", "real:husband"},
		} {
			if _, err := tx.ExecContext(ctx, `
				INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
				VALUES (?, ?, 'custom', ?, '[]', 2.0, 1, 1)`,
				row.term, row.scope, row.term); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}

	pull, err := svc.Pull(ctx, 0, []string{"real:family", "real:husband"})
	if err != nil {
		t.Fatal(err)
	}
	terms := map[string]bool{}
	for _, l := range pull.LexiconEntries {
		terms[l.Term] = true
	}
	if !terms["伊可新"] || !terms["工作术语"] {
		t.Fatalf("expected allowed lexicon entries, got %+v", pull.LexiconEntries)
	}
	if terms["私人暗号"] {
		t.Fatalf("pull leaked real:wife lexicon entry: %+v", pull.LexiconEntries)
	}
}

func TestTrimAckedRawEvents14Days(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	now := time.Now()
	oldMs := now.AddDate(0, 0, -20).UnixMilli()
	recentMs := now.AddDate(0, 0, -2).UnixMilli()

	_, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{
			{DeviceID: "dev_husband", Seq: 1, EventID: "old-1", Scope: "real:family", Kind: "voice_note", PayloadJSON: `{}`, CreatedAtMs: oldMs},
			{DeviceID: "dev_husband", Seq: 2, EventID: "recent-2", Scope: "real:family", Kind: "voice_note", PayloadJSON: `{}`, CreatedAtMs: recentMs},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	deleted, err := svc.TrimAckedRawEvents(ctx, now.AddDate(0, 0, -14).UnixMilli())
	if err != nil {
		t.Fatal(err)
	}
	if deleted != 1 {
		t.Fatalf("expected 1 old acked event trimmed, got %d", deleted)
	}

	var remaining int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM raw_events`).Scan(&remaining)
	if remaining != 1 {
		t.Fatalf("expected 1 remaining recent event, got %d", remaining)
	}
}

func TestMultiDeviceHubSeqCausality(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	now := time.Now().UnixMilli()

	// Husband has high device seq=500 yesterday; wife has low device seq=20 today.
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_husband", Seq: 500, EventID: "h-500",
			Scope: "real:family", Kind: "voice_note", PayloadJSON: `{"text":"奶粉1段"}`, CreatedAtMs: now - 86400_000,
		}},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_wife",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_wife", Seq: 20, EventID: "w-20",
			Scope: "real:family", Kind: "voice_note", PayloadJSON: `{"text":"今天换奶粉2段"}`, CreatedAtMs: now,
		}},
	}); err != nil {
		t.Fatal(err)
	}

	var hHubSeq, wHubSeq int64
	_ = store.DB.QueryRow(`SELECT hub_seq FROM raw_events WHERE event_id = 'h-500'`).Scan(&hHubSeq)
	_ = store.DB.QueryRow(`SELECT hub_seq FROM raw_events WHERE event_id = 'w-20'`).Scan(&wHubSeq)
	if !(hHubSeq > 0 && wHubSeq > hHubSeq) {
		t.Fatalf("expected monotonic hub_seq (wife > husband > 0), got husband=%d wife=%d", hHubSeq, wHubSeq)
	}

	// Wife's newer card (hub_seq=2) cleanly overwrites husband's older card (hub_seq=1).
	if ok, err := svc.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
		CardID: "card-formula", Scope: "real:family", Kind: "fact", Status: "current",
		CurrentBasisSeq: hHubSeq, Title: "奶粉", BodyText: "1段", KeywordsJSON: "[]", EvidenceJSON: "[]",
	}); err != nil || !ok {
		t.Fatalf("husband initial upsert failed: ok=%v err=%v", ok, err)
	}
	if ok, err := svc.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
		CardID: "card-formula", Scope: "real:family", Kind: "fact", Status: "current",
		CurrentBasisSeq: wHubSeq, Title: "奶粉", BodyText: "2段", KeywordsJSON: "[]", EvidenceJSON: "[]",
	}); err != nil || !ok {
		t.Fatalf("wife newer hub_seq upsert should succeed, got ok=%v err=%v", ok, err)
	}
}

func TestHandshakeAndPullIncludeRunningOutboxSessionKey(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	if _, err := store.DB.ExecContext(ctx, `
		INSERT INTO mcp_outbox(job_id, tool_name, args_json, state, result_summary, session_key, created_at_ms, updated_at_ms)
		VALUES ('job-running', 'agy.dispatch_coding_task', '{}', 'running', 'working', 'acp:agy/sess/1', 10, 20)`); err != nil {
		t.Fatal(err)
	}
	hs, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{DeviceID: "dev_husband"})
	if err != nil {
		t.Fatal(err)
	}
	if hs.OutboxUpdatesCount != 1 || !hs.NeedsPull {
		t.Fatalf("handshake outbox updates=%d needs_pull=%v", hs.OutboxUpdatesCount, hs.NeedsPull)
	}
	pull, err := svc.Pull(ctx, 0, []string{"real:family"})
	if err != nil {
		t.Fatal(err)
	}
	if len(pull.MCPOutbox) != 1 {
		t.Fatalf("pull outbox len=%d", len(pull.MCPOutbox))
	}
	job := pull.MCPOutbox[0]
	if job.State != "running" || job.SessionKey != "acp:agy/sess/1" {
		t.Fatalf("pull outbox job=%+v", job)
	}
}

func TestLateBindingPushMaterializesStandaloneEvents(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	now := time.Now().UnixMilli()
	embedB64 := base64.StdEncoding.EncodeToString(make([]byte, 512*4))

	// Phone ran standalone for months, accumulating local card_upsert, card_delete,
	// lexicon_upsert, and face_anchor_upsert events. Pairing NAS later replays them.
	_, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{
			{
				DeviceID:    "dev_husband",
				Seq:         1,
				EventID:     "ev-card-1",
				Scope:       "real:family",
				Kind:        "card_upsert",
				PayloadJSON: `{"card_id":"local-1","kind":"fact","title":"奶粉段位","body_text":"已经换到2段","keywords_json":"[\"奶粉\"]","evidence_json":"[{\"quote\":\"换到2段\"}]","updated_at_ms":1000}`,
				CreatedAtMs: now - 5000,
			},
			{
				DeviceID:    "dev_husband",
				Seq:         2,
				EventID:     "ev-card-2",
				Scope:       "real:family",
				Kind:        "card_upsert",
				PayloadJSON: `{"card_id":"local-2","kind":"fact","title":"临时提醒","body_text":"待归档","updated_at_ms":1100}`,
				CreatedAtMs: now - 4000,
			},
			{
				DeviceID:    "dev_husband",
				Seq:         3,
				EventID:     "ev-card-2-del",
				Scope:       "real:family",
				Kind:        "card_delete",
				PayloadJSON: `{"card_id":"local-2","updated_at_ms":1200}`,
				CreatedAtMs: now - 3000,
			},
			{
				DeviceID:    "dev_husband",
				Seq:         4,
				EventID:     "ev-lex-1",
				Scope:       "real:family",
				Kind:        "lexicon_upsert",
				PayloadJSON: `{"term":"糯米","category":"family","pinyin_norm":"nuomi","wrong_aliases":["诺米"],"logit_boost":2.5,"updated_at_ms":1300}`,
				CreatedAtMs: now - 2000,
			},
			{
				DeviceID:    "dev_husband",
				Seq:         5,
				EventID:     "ev-face-1",
				Scope:       "real:family",
				Kind:        "face_anchor_upsert",
				PayloadJSON: fmt.Sprintf(`{"anchor_id":"face-1","person_id":"baby","display_name":"糯米","age_stage_tag":"12m","embedding_f32_b64":%q,"active":1,"created_at_ms":1400}`, embedB64),
				CreatedAtMs: now - 1000,
			},
		},
	})
	if err != nil {
		t.Fatalf("late-binding push failed: %v", err)
	}

	pull, err := svc.Pull(ctx, 0, []string{"real:family"})
	if err != nil {
		t.Fatalf("pull failed: %v", err)
	}
	if pull.KBRevision <= 0 {
		t.Fatalf("expected kb_revision > 0 after materialized push, got %d", pull.KBRevision)
	}

	cards := map[string]syncfeed.MemoryCard{}
	for _, c := range pull.MemoryCards {
		cards[c.CardID] = c
	}
	if c, ok := cards["local-1"]; !ok || c.Status != "current" || c.BodyText != "已经换到2段" {
		t.Fatalf("expected materialized local-1 card, got %+v", cards["local-1"])
	}
	if c, ok := cards["local-2"]; !ok || c.Status != "archived" {
		t.Fatalf("expected archived local-2 card after card_delete, got %+v", cards["local-2"])
	}

	// Archived card must not remain in FTS5 index.
	var ftsHits int
	if err := store.DB.QueryRow(`SELECT COUNT(*) FROM memory_cards_fts WHERE card_id = 'local-2'`).Scan(&ftsHits); err != nil {
		t.Fatal(err)
	}
	if ftsHits != 0 {
		t.Fatalf("expected archived local-2 removed from FTS5, got %d rows", ftsHits)
	}

	if len(pull.LexiconEntries) != 1 || pull.LexiconEntries[0].Term != "糯米" {
		t.Fatalf("expected materialized lexicon entry 糯米, got %+v", pull.LexiconEntries)
	}
	if len(pull.FaceAnchors) != 1 || pull.FaceAnchors[0].DisplayName != "糯米" {
		t.Fatalf("expected materialized face anchor 糯米, got %+v", pull.FaceAnchors)
	}
}

func TestLateOfflineEditDoesNotOverwriteNewerTimestampAndCrossScopeDenied(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()

	// 1. Wife pushes newer edit (t=2000) first -> hub_seq=1.
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_wife",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_wife", Seq: 1, EventID: "w-card-1", Scope: "real:family", Kind: "card_upsert",
			PayloadJSON: `{"card_id":"card-shared","title":"Formula","body_text":"Stage 2","updated_at_ms":2000}`,
			CreatedAtMs: 2000,
		}},
	}); err != nil {
		t.Fatalf("wife push: %v", err)
	}

	// 2. Husband pushes older offline edit (t=1000) later -> hub_seq=2; must NOT overwrite t=2000.
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_husband", Seq: 1, EventID: "h-card-1", Scope: "real:family", Kind: "card_upsert",
			PayloadJSON: `{"card_id":"card-shared","title":"Formula","body_text":"Stage 1","updated_at_ms":1000}`,
			CreatedAtMs: 1000,
		}},
	}); err != nil {
		t.Fatalf("husband stale push: %v", err)
	}

	pull, err := svc.Pull(ctx, 0, []string{"real:family"})
	if err != nil || len(pull.MemoryCards) != 1 || pull.MemoryCards[0].BodyText != "Stage 2" {
		t.Fatalf("stale higher-hub_seq event overwrote newer timestamp: %+v err=%v", pull.MemoryCards, err)
	}

	// 3. Cross-scope card_upsert or card_delete against a private card must fail and preserve FTS5.
	if _, err := svc.UpsertMemoryCard(ctx, syncfeed.MemoryCard{
		CardID: "card-husband-secret", Scope: "real:husband", Kind: "fact", Status: "current",
		Title: "Gift", BodyText: "Surprise necklace", KeywordsJSON: "[]", EvidenceJSON: "[]", UpdatedAtMs: 3000,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_wife",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_wife", Seq: 2, EventID: "w-hijack", Scope: "real:wife", Kind: "card_delete",
			PayloadJSON: `{"card_id":"card-husband-secret","updated_at_ms":4000}`, CreatedAtMs: 4000,
		}},
	}); err == nil {
		t.Fatalf("expected cross-scope card_delete to fail")
	}
	var ftsCount int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM memory_cards_fts WHERE card_id = 'card-husband-secret'`).Scan(&ftsCount)
	if ftsCount != 1 {
		t.Fatalf("expected FTS5 entry preserved after rejected cross-scope delete, got %d", ftsCount)
	}
}


