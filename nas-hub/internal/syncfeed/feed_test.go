package syncfeed_test

import (
	"context"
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
