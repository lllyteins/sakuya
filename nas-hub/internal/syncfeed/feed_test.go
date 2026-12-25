package syncfeed_test

import (
	"context"
	"database/sql"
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
