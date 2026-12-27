package syncfeed_test

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func TestSyncHubIDPersistsAcrossReopen(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "hub.sqlite")
	store1, err := storage.Open(dbPath)
	if err != nil {
		t.Fatalf("open 1: %v", err)
	}
	id1, err := store1.SyncHubID(context.Background())
	if err != nil {
		t.Fatalf("SyncHubID 1: %v", err)
	}
	if len(id1) != 32 || id1 != strings.ToLower(id1) {
		t.Fatalf("expected 32-char lowercase hex hub_id, got %q", id1)
	}
	if _, err := hex.DecodeString(id1); err != nil {
		t.Fatalf("hub_id is not valid hex %q: %v", id1, err)
	}
	if err := store1.Close(); err != nil {
		t.Fatal(err)
	}

	store2, err := storage.Open(dbPath)
	if err != nil {
		t.Fatalf("open 2: %v", err)
	}
	defer store2.Close()
	id2, err := store2.SyncHubID(context.Background())
	if err != nil {
		t.Fatalf("SyncHubID 2: %v", err)
	}
	if id2 != id1 {
		t.Fatalf("hub_id changed across reopen: %q -> %q", id1, id2)
	}

	// A separate DB must get a different hub_id.
	otherStore, err := storage.Open(filepath.Join(t.TempDir(), "other.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer otherStore.Close()
	otherID, err := otherStore.SyncHubID(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if otherID == id1 {
		t.Fatalf("expected distinct hub_id for distinct DB, both got %q", id1)
	}
}

func TestReceiptsSurviveRawEventsTrimAndLegacyFallback(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	now := time.Now()
	oldMs := now.AddDate(0, 0, -20).UnixMilli()

	payload1 := `{"text":"old note 1"}`
	payload2 := `{"text":"legacy raw event"}`

	pushResp, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID:    "dev_husband",
			Seq:         5,
			EventID:     "ev-old-5",
			Scope:       "real:family",
			Kind:        "voice_note",
			PayloadJSON: payload1,
			CreatedAtMs: oldMs,
		}},
	})
	if err != nil {
		t.Fatalf("push: %v", err)
	}
	if pushResp.HubID == "" || pushResp.AckedSeq != 5 || pushResp.AcceptedCount != 1 {
		t.Fatalf("unexpected push resp: %+v", pushResp)
	}
	if len(pushResp.ConfirmedEventIDs) != 1 || pushResp.ConfirmedEventIDs[0] != "ev-old-5" {
		t.Fatalf("unexpected confirmed_event_ids: %+v", pushResp.ConfirmedEventIDs)
	}

	// Insert a pre-receipt legacy row directly into raw_events (no sync_receipts row yet).
	if _, err := store.DB.ExecContext(ctx, `
		INSERT INTO raw_events(device_id, seq, hub_seq, event_id, scope, kind, payload_json, created_at_ms, nas_acked)
		VALUES ('dev_husband', 6, 99, 'ev-legacy-6', 'real:family', 'voice_note', ?, ?, 1)`,
		payload2, oldMs); err != nil {
		t.Fatal(err)
	}

	// Trim all old raw_events (both ev-old-5 and ev-legacy-6).
	deleted, err := svc.TrimAckedRawEvents(ctx, now.AddDate(0, 0, -14).UnixMilli())
	if err != nil {
		t.Fatalf("trim: %v", err)
	}
	if deleted != 2 {
		t.Fatalf("expected 2 deleted raw_events, got %d", deleted)
	}
	var rawCount int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM raw_events`).Scan(&rawCount)
	if rawCount != 0 {
		t.Fatalf("expected 0 raw_events after trim, got %d", rawCount)
	}

	// Handshake must still know watermark 6 and return original seq for both events, and 0 for unknown.
	hs, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: pushResp.HubID,
		ReceiptChecks: []syncfeed.ReceiptCheck{
			{EventID: "ev-old-5", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(payload1)},
			{EventID: "ev-legacy-6", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(payload2)},
			{EventID: "ev-unknown", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(`{}`)},
		},
	})
	if err != nil {
		t.Fatalf("handshake after trim: %v", err)
	}
	if hs.HubID != pushResp.HubID {
		t.Fatalf("hub_id mismatch: %q vs %q", hs.HubID, pushResp.HubID)
	}
	if hs.NASKnownSeq != 6 {
		t.Fatalf("expected nas_known_seq=6 from sync_receipts after raw_events trim, got %d", hs.NASKnownSeq)
	}
	if hs.Receipts["ev-old-5"] != 5 || hs.Receipts["ev-legacy-6"] != 6 {
		t.Fatalf("expected positive receipts after trim, got %+v", hs.Receipts)
	}
	unknownVal, hasUnknown := hs.Receipts["ev-unknown"]
	if !hasUnknown || unknownVal != 0 {
		t.Fatalf("expected ev-unknown explicitly 0, present=%v val=%d", hasUnknown, unknownVal)
	}

	// Attempting to reuse seq=5 with a different event_id after raw_events was trimmed must still fail.
	_, err = svc.Push(ctx, syncfeed.PushRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: pushResp.HubID,
		Events: []syncfeed.RawEvent{{
			DeviceID:    "dev_husband",
			Seq:         5,
			EventID:     "ev-different-at-5",
			Scope:       "real:family",
			Kind:        "voice_note",
			PayloadJSON: `{"text":"collision"}`,
			CreatedAtMs: now.UnixMilli(),
		}},
	})
	if !errors.Is(err, syncfeed.ErrEventConflict) {
		t.Fatalf("expected ErrEventConflict for seq occupied in sync_receipts, got %v", err)
	}
}

func TestDuplicateIdempotencyAndConflictErrors(t *testing.T) {
	store, svc := openTestService(t)
	ctx := context.Background()
	nowMs := time.Now().UnixMilli()

	cardPayload := `{"card_id":"c-1","kind":"fact","title":"牛奶","body_text":"每天200ml","updated_at_ms":1000}`
	ev1 := syncfeed.RawEvent{
		DeviceID:    "dev_husband",
		Seq:         1,
		EventID:     "ev-1",
		Scope:       "real:family",
		Kind:        "card_upsert",
		PayloadJSON: cardPayload,
		CreatedAtMs: nowMs,
	}

	resp1, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events:   []syncfeed.RawEvent{ev1},
	})
	if err != nil {
		t.Fatalf("initial push: %v", err)
	}
	if resp1.AcceptedCount != 1 || len(resp1.ConfirmedEventIDs) != 1 || resp1.ConfirmedEventIDs[0] != "ev-1" {
		t.Fatalf("unexpected initial push resp: %+v", resp1)
	}
	revBefore, _ := store.KBRevision(ctx)

	// Re-pushing exact same event must be idempotent: confirmed, accepted_count=0, no extra kb_revision bump.
	respDup, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: resp1.HubID,
		Events:        []syncfeed.RawEvent{ev1},
	})
	if err != nil {
		t.Fatalf("idempotent duplicate push failed: %v", err)
	}
	if respDup.AcceptedCount != 0 || len(respDup.ConfirmedEventIDs) != 1 || respDup.ConfirmedEventIDs[0] != "ev-1" || respDup.AckedSeq != 1 {
		t.Fatalf("unexpected duplicate push resp: %+v", respDup)
	}
	revAfter, _ := store.KBRevision(ctx)
	if revAfter != revBefore {
		t.Fatalf("idempotent duplicate bumped kb_revision: %d -> %d", revBefore, revAfter)
	}

	// Conflicting payload for same event_id must fail (never silently succeed).
	conflictCases := []struct {
		name string
		req  syncfeed.PushRequest
	}{
		{
			name: "payload_mismatch",
			req: syncfeed.PushRequest{
				DeviceID: "dev_husband",
				Events: []syncfeed.RawEvent{{
					DeviceID: "dev_husband", Seq: 1, EventID: "ev-1", Scope: "real:family", Kind: "card_upsert",
					PayloadJSON: `{"card_id":"c-1","kind":"fact","title":"牛奶","body_text":"改了内容","updated_at_ms":1000}`,
					CreatedAtMs: nowMs,
				}},
			},
		},
		{
			name: "scope_mismatch",
			req: syncfeed.PushRequest{
				DeviceID: "dev_husband",
				Events: []syncfeed.RawEvent{{
					DeviceID: "dev_husband", Seq: 1, EventID: "ev-1", Scope: "real:husband", Kind: "card_upsert",
					PayloadJSON: cardPayload, CreatedAtMs: nowMs,
				}},
			},
		},
		{
			name: "kind_mismatch",
			req: syncfeed.PushRequest{
				DeviceID: "dev_husband",
				Events: []syncfeed.RawEvent{{
					DeviceID: "dev_husband", Seq: 1, EventID: "ev-1", Scope: "real:family", Kind: "voice_note",
					PayloadJSON: cardPayload, CreatedAtMs: nowMs,
				}},
			},
		},
		{
			name: "device_mismatch_same_event_id",
			req: syncfeed.PushRequest{
				DeviceID: "dev_wife",
				Events: []syncfeed.RawEvent{{
					DeviceID: "dev_wife", Seq: 1, EventID: "ev-1", Scope: "real:family", Kind: "card_upsert",
					PayloadJSON: cardPayload, CreatedAtMs: nowMs,
				}},
			},
		},
		{
			name: "seq_occupied_by_other_event",
			req: syncfeed.PushRequest{
				DeviceID: "dev_husband",
				Events: []syncfeed.RawEvent{{
					DeviceID: "dev_husband", Seq: 1, EventID: "ev-other", Scope: "real:family", Kind: "voice_note",
					PayloadJSON: `{"text":"other"}`, CreatedAtMs: nowMs,
				}},
			},
		},
	}

	for _, tc := range conflictCases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := svc.Push(ctx, tc.req)
			if !errors.Is(err, syncfeed.ErrEventConflict) {
				t.Fatalf("case %s: expected ErrEventConflict, got %v", tc.name, err)
			}
		})
	}

	// Atomicity: a batch containing a valid new event followed by a conflicting event must roll back completely.
	_, err = svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{
			{
				DeviceID: "dev_husband", Seq: 2, EventID: "ev-2-rollback", Scope: "real:family", Kind: "voice_note",
				PayloadJSON: `{"text":"should roll back"}`, CreatedAtMs: nowMs,
			},
			{
				DeviceID: "dev_husband", Seq: 1, EventID: "ev-1", Scope: "real:family", Kind: "card_upsert",
				PayloadJSON: `{"tampered":true}`, CreatedAtMs: nowMs,
			},
		},
	})
	if !errors.Is(err, syncfeed.ErrEventConflict) {
		t.Fatalf("expected batch ErrEventConflict, got %v", err)
	}
	var rolledBackRaw, rolledBackReceipt int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM raw_events WHERE event_id = 'ev-2-rollback'`).Scan(&rolledBackRaw)
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM sync_receipts WHERE event_id = 'ev-2-rollback'`).Scan(&rolledBackReceipt)
	if rolledBackRaw != 0 || rolledBackReceipt != 0 {
		t.Fatalf("failed batch was not atomic: raw=%d receipt=%d", rolledBackRaw, rolledBackReceipt)
	}
}

func TestReceiptChecksValidationBatchLimitAndHubMismatch(t *testing.T) {
	_, svc := openTestService(t)
	ctx := context.Background()

	payload := `{"text":"hello"}`
	pushResp, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_husband", Seq: 3, EventID: "ev-3", Scope: "real:family", Kind: "voice_note",
			PayloadJSON: payload, CreatedAtMs: time.Now().UnixMilli(),
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// Mismatched payload/scope/kind/device in receipt_checks must return 0 (never falsely confirm).
	hs, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: pushResp.HubID,
		ReceiptChecks: []syncfeed.ReceiptCheck{
			{EventID: "ev-3", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(`{"text":"wrong"}`)},
		},
	})
	if err != nil {
		t.Fatalf("handshake mismatch payload: %v", err)
	}
	if val, ok := hs.Receipts["ev-3"]; !ok || val != 0 {
		t.Fatalf("expected 0 for mismatched payload receipt check, ok=%v val=%d", ok, val)
	}

	// Another device checking ev-3 must get 0.
	hsWife, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_wife",
		ExpectedHubID: pushResp.HubID,
		ReceiptChecks: []syncfeed.ReceiptCheck{
			{EventID: "ev-3", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(payload)},
		},
	})
	if err != nil {
		t.Fatalf("wife handshake: %v", err)
	}
	if val, ok := hsWife.Receipts["ev-3"]; !ok || val != 0 {
		t.Fatalf("expected 0 for cross-device receipt check, ok=%v val=%d", ok, val)
	}

	// Exactly 128 checks succeeds; 129 checks fails.
	checks128 := make([]syncfeed.ReceiptCheck, syncfeed.MaxReceiptChecks)
	emptySHA := syncfeed.PayloadSHA256(`{}`)
	for i := range checks128 {
		checks128[i] = syncfeed.ReceiptCheck{
			EventID:       fmt.Sprintf("missing-%d", i),
			Scope:         "real:family",
			Kind:          "voice_note",
			PayloadSHA256: emptySHA,
		}
	}
	hs128, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: pushResp.HubID,
		ReceiptChecks: checks128,
	})
	if err != nil {
		t.Fatalf("128 receipt_checks should succeed: %v", err)
	}
	if len(hs128.Receipts) != syncfeed.MaxReceiptChecks {
		t.Fatalf("expected %d receipts, got %d", syncfeed.MaxReceiptChecks, len(hs128.Receipts))
	}

	checks129 := append(checks128, syncfeed.ReceiptCheck{
		EventID: "missing-128", Scope: "real:family", Kind: "voice_note", PayloadSHA256: emptySHA,
	})
	if _, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: pushResp.HubID,
		ReceiptChecks: checks129,
	}); !errors.Is(err, syncfeed.ErrInvalidRequest) {
		t.Fatalf("expected ErrInvalidRequest for 129 receipt_checks, got %v", err)
	}

	// Wrong expected_hub_id rejected on Handshake, Push, and PullWithExpectedHub.
	wrongHub := strings.Repeat("0", 32)
	if wrongHub == pushResp.HubID {
		wrongHub = strings.Repeat("f", 32)
	}
	if _, err := svc.Handshake(ctx, syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: wrongHub,
	}); !errors.Is(err, syncfeed.ErrHubMismatch) {
		t.Fatalf("expected ErrHubMismatch on Handshake, got %v", err)
	}
	if _, err := svc.Push(ctx, syncfeed.PushRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: wrongHub,
	}); !errors.Is(err, syncfeed.ErrHubMismatch) {
		t.Fatalf("expected ErrHubMismatch on Push, got %v", err)
	}
	if _, err := svc.PullWithExpectedHub(ctx, 0, []string{"real:family"}, wrongHub); !errors.Is(err, syncfeed.ErrHubMismatch) {
		t.Fatalf("expected ErrHubMismatch on PullWithExpectedHub, got %v", err)
	}
	pullOK, err := svc.PullWithExpectedHub(ctx, 0, []string{"real:family"}, pushResp.HubID)
	if err != nil || pullOK.HubID != pushResp.HubID {
		t.Fatalf("expected PullWithExpectedHub ok with matching hub_id, got %+v err=%v", pullOK, err)
	}
	if _, err := svc.PullWithExpectedHub(ctx, -1, []string{"real:family"}, pushResp.HubID); !errors.Is(err, syncfeed.ErrInvalidRequest) {
		t.Fatalf("expected ErrInvalidRequest for negative since_rev, got %v", err)
	}
}
