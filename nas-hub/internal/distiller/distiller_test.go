package distiller_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/distiller"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func TestDistillerQuoteValidationAndTTL(t *testing.T) {
	store, err := storage.Open(filepath.Join(t.TempDir(), "hub.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	feed := syncfeed.NewService(store)
	ctx := context.Background()
	now := time.Now().UnixMilli()

	_, err = feed.Push(ctx, syncfeed.PushRequest{
		DeviceID: "dev_wife",
		Events: []syncfeed.RawEvent{{
			DeviceID:    "dev_wife",
			Seq:         1,
			EventID:     "ev-1",
			Scope:       "real:family",
			Kind:        "voice_note",
			PayloadJSON: `{"text":"今天开始给宝宝吃伊可新，取件码8848"}`,
			CreatedAtMs: now - 1000,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}

	pastTTL := now - 500
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		out := distiller.DistillOutput{
			Cards: []distiller.DistilledCard{
				{
					CardID:          "c-valid",
					Kind:            "fact",
					Status:          "current",
					CurrentBasisSeq: 999999, // LLM-provided value must be ignored
					Title:           "宝宝维生素",
					BodyText:        "开始补充伊可新",
					Keywords:        []string{"伊可新"},
					Evidence:        []distiller.Evidence{{EventID: "ev-1", Quote: "给宝宝吃伊可新", SaidAtMs: now - 1000}},
				},
				{
					CardID:      "c-ttl",
					Kind:        "episode",
					Status:      "current",
					Title:       "取件码",
					BodyText:    "8848",
					Keywords:    []string{"取件码"},
					Evidence:    []distiller.Evidence{{EventID: "ev-1", Quote: "取件码8848", SaidAtMs: now - 1000}},
					ExpiresAtMs: &pastTTL,
				},
				{
					CardID:   "c-hallucinated",
					Kind:     "fact",
					Status:   "current",
					Title:    "编造的卡片",
					BodyText: "不存在的原话",
					Keywords: []string{"fake"},
					Evidence: []distiller.Evidence{{EventID: "ev-1", Quote: "这段话根本没说过", SaidAtMs: now - 1000}},
				},
			},
			Lexicon: []distiller.DistilledLexicon{
				{Term: "伊可新", Category: "baby_med", PinyinNorm: "yikexin", WrongAliases: []string{"一棵心"}},
			},
		}
		b, _ := json.Marshal(out)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"content": []map[string]string{{"type": "text", "text": string(b)}},
		})
	}))
	defer srv.Close()

	d := distiller.New(store, feed, config.DeepSeekConfig{
		BaseURL:      srv.URL,
		APIKey:       "test-key",
		DistillModel: "deepseek-flash",
	}, srv.Client())

	applied, rejected, lexAdded, err := d.DistillScope(ctx, "real:family", now-10000, now)
	if err != nil {
		t.Fatal(err)
	}
	if applied != 2 || rejected != 1 || lexAdded != 1 {
		t.Fatalf("unexpected distill result: applied=%d rejected=%d lex=%d", applied, rejected, lexAdded)
	}

	var basisSeq int64
	if err := store.DB.QueryRow(`SELECT current_basis_seq FROM memory_cards WHERE card_id = 'c-valid'`).Scan(&basisSeq); err != nil {
		t.Fatal(err)
	}
	var eventHubSeq int64
	if err := store.DB.QueryRow(`SELECT hub_seq FROM raw_events WHERE event_id = 'ev-1'`).Scan(&eventHubSeq); err != nil {
		t.Fatal(err)
	}
	if eventHubSeq <= 0 || basisSeq != eventHubSeq {
		t.Fatalf("expected card basis_seq=%d from evidence hub_seq, got %d", eventHubSeq, basisSeq)
	}

	expired, err := d.ExpirePastCards(ctx, now)
	if err != nil || expired != 1 {
		t.Fatalf("expected 1 expired TTL card, got %d err=%v", expired, err)
	}
}
