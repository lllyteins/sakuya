package httpapi_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/httpapi"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func TestHTTPAPISyncCASAndRange(t *testing.T) {
	dir := t.TempDir()
	cfg := config.Default()
	cfg.Server.ReviewPasscode = "lan-pass-2026"
	cfg.Server.AuthTokens = map[string]config.DeviceAuth{
		"dev_husband": {Token: "tok-h", AllowedScopes: []string{"real:family", "real:husband"}},
		"dev_wife":    {Token: "tok-w", AllowedScopes: []string{"real:family", "real:wife"}},
	}
	cfg.Storage.HotSSDDir = filepath.Join(dir, "hot")
	cfg.Storage.ColdHDDDir = filepath.Join(dir, "cold")
	cfg.Storage.ModelsStaticDir = filepath.Join(dir, "models")
	_ = os.MkdirAll(cfg.Storage.ModelsStaticDir, 0o755)
	_ = os.WriteFile(filepath.Join(cfg.Storage.ModelsStaticDir, "sample.bin"), []byte("0123456789abcdef"), 0o644)

	store, err := storage.Open(cfg.HotDBPath())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	cas, err := storage.NewCASStore(cfg.CASDir())
	if err != nil {
		t.Fatal(err)
	}
	feed := syncfeed.NewService(store)
	srv := httptest.NewServer(httpapi.NewServer(cfg, store, cas, feed).Handler())
	defer srv.Close()

	// Missing token -> 401
	res, err := http.Get(srv.URL + "/family/v1/sync/pull")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", res.StatusCode)
	}

	// CAS PUT -> 201 Created, then 200 AlreadyExists
	payload := []byte("voicepack-tensor-bytes")
	sum := sha256.Sum256(payload)
	hash := hex.EncodeToString(sum[:])

	putReq, _ := http.NewRequest(http.MethodPut, srv.URL+"/family/v1/assets/"+hash, bytes.NewReader(payload))
	putReq.Header.Set("Authorization", "Bearer tok-h")
	res1, err := http.DefaultClient.Do(putReq)
	if err != nil {
		t.Fatal(err)
	}
	res1.Body.Close()
	if res1.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 Created, got %d", res1.StatusCode)
	}

	putReq2, _ := http.NewRequest(http.MethodPut, srv.URL+"/family/v1/assets/"+hash, bytes.NewReader(payload))
	putReq2.Header.Set("Authorization", "Bearer tok-h")
	res2, err := http.DefaultClient.Do(putReq2)
	if err != nil {
		t.Fatal(err)
	}
	var body2 map[string]any
	_ = json.NewDecoder(res2.Body).Decode(&body2)
	res2.Body.Close()
	if res2.StatusCode != http.StatusOK || body2["status"] != "AlreadyExists" {
		t.Fatalf("expected 200 AlreadyExists, got %d %v", res2.StatusCode, body2)
	}

	// Static Range download -> 206 Partial Content
	rangeReq, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/static/models/sample.bin", nil)
	rangeReq.Header.Set("Authorization", "Bearer tok-h")
	rangeReq.Header.Set("Range", "bytes=4-7")
	res3, err := http.DefaultClient.Do(rangeReq)
	if err != nil {
		t.Fatal(err)
	}
	buf := new(bytes.Buffer)
	_, _ = buf.ReadFrom(res3.Body)
	res3.Body.Close()
	if res3.StatusCode != http.StatusPartialContent || buf.String() != "4567" {
		t.Fatalf("expected 206 '4567', got %d %q", res3.StatusCode, buf.String())
	}

	// Device spoofing: dev_husband token pushing as dev_wife -> 403 Forbidden
	spoofReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/handshake",
		bytes.NewReader([]byte(`{"device_id":"dev_wife","local_head_seq":0}`)))
	spoofReq.Header.Set("Authorization", "Bearer tok-h")
	res4, err := http.DefaultClient.Do(spoofReq)
	if err != nil {
		t.Fatal(err)
	}
	res4.Body.Close()
	if res4.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden on spoofed device_id, got %d", res4.StatusCode)
	}

	// Scope ACL (Spec-6 / P0-5): seed a real:wife private card and verify dev_husband cannot pull or push it.
	_, _ = feed.UpsertMemoryCard(t.Context(), syncfeed.MemoryCard{
		CardID: "wife-secret", Scope: "real:wife", Kind: "fact", Status: "current",
		CurrentBasisSeq: 1, Title: "Private", BodyText: "Wife secret", KeywordsJSON: "[]", EvidenceJSON: "[]",
	})
	_, _ = feed.UpsertMemoryCard(t.Context(), syncfeed.MemoryCard{
		CardID: "fam-shared", Scope: "real:family", Kind: "fact", Status: "current",
		CurrentBasisSeq: 2, Title: "Shared", BodyText: "Family card", KeywordsJSON: "[]", EvidenceJSON: "[]",
	})

	crossPull, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/sync/pull?scopes=real:wife", nil)
	crossPull.Header.Set("Authorization", "Bearer tok-h")
	crossRes, err := http.DefaultClient.Do(crossPull)
	if err != nil {
		t.Fatal(err)
	}
	crossRes.Body.Close()
	if crossRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when dev_husband pulls real:wife, got %d", crossRes.StatusCode)
	}

	// Empty scopes query must default to device allowed_scopes (never leak real:wife).
	defPull, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/sync/pull", nil)
	defPull.Header.Set("Authorization", "Bearer tok-h")
	defRes, err := http.DefaultClient.Do(defPull)
	if err != nil {
		t.Fatal(err)
	}
	var pullBody syncfeed.PullResponse
	_ = json.NewDecoder(defRes.Body).Decode(&pullBody)
	defRes.Body.Close()
	for _, c := range pullBody.MemoryCards {
		if c.Scope == "real:wife" {
			t.Fatalf("default pull leaked private wife card: %+v", c)
		}
	}

	// Cross-scope push must return 403.
	crossPush, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/push",
		bytes.NewReader([]byte(`{"device_id":"dev_husband","events":[{"device_id":"dev_husband","seq":1,"event_id":"e1","scope":"real:wife","kind":"voice_note","payload_json":"{}","created_at_ms":1}]}`)))
	crossPush.Header.Set("Authorization", "Bearer tok-h")
	crossPushRes, _ := http.DefaultClient.Do(crossPush)
	crossPushRes.Body.Close()
	if crossPushRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-scope push, got %d", crossPushRes.StatusCode)
	}

	// Review API requires auth (401 without cookie, 401 with legacy ?token=, 200 after POST /api/review/login HttpOnly cookie).
	res5, _ := http.Get(srv.URL + "/api/review/faces")
	res5.Body.Close()
	if res5.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on unauthenticated /api/review/faces, got %d", res5.StatusCode)
	}
	resLegacy, _ := http.Get(srv.URL + "/api/review/faces?token=tok-h")
	resLegacy.Body.Close()
	if resLegacy.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 when passing ?token= in URL query, got %d", resLegacy.StatusCode)
	}
	loginRes, err := http.Post(srv.URL+"/api/review/login", "application/json",
		bytes.NewReader([]byte(`{"passcode":"lan-pass-2026"}`)))
	if err != nil {
		t.Fatal(err)
	}
	cookies := loginRes.Cookies()
	loginRes.Body.Close()
	if loginRes.StatusCode != http.StatusOK || len(cookies) == 0 || !cookies[0].HttpOnly {
		t.Fatalf("expected 200 + HttpOnly cookie from /api/review/login, got %d cookies=%v", loginRes.StatusCode, cookies)
	}
	cookieReq, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/review/faces", nil)
	cookieReq.AddCookie(cookies[0])
	res6, err := http.DefaultClient.Do(cookieReq)
	if err != nil {
		t.Fatal(err)
	}
	res6.Body.Close()
	if res6.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on cookie-authed /api/review/faces, got %d", res6.StatusCode)
	}

	// Admin import endpoint
	impReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/import",
		bytes.NewReader([]byte(`{"lexicon":[{"term":"伊可新","pinyin_norm":"yikexin","wrong_aliases":"[\"一棵心\"]"}]}`)))
	impReq.Header.Set("Authorization", "Bearer tok-h")
	res7, err := http.DefaultClient.Do(impReq)
	if err != nil {
		t.Fatal(err)
	}
	var impResp map[string]any
	_ = json.NewDecoder(res7.Body).Decode(&impResp)
	res7.Body.Close()
	if res7.StatusCode != http.StatusOK || impResp["lexicon_imported"] != float64(1) {
		t.Fatalf("expected admin import ok, got %d %v", res7.StatusCode, impResp)
	}
}

func TestFailClosedWhenAuthTokensEmpty(t *testing.T) {
	dir := t.TempDir()
	cfg := config.Default()
	cfg.Storage.HotSSDDir = filepath.Join(dir, "hot")
	cfg.Storage.ColdHDDDir = filepath.Join(dir, "cold")
	cfg.Storage.ModelsStaticDir = filepath.Join(dir, "models")
	store, err := storage.Open(cfg.HotDBPath())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	cas, _ := storage.NewCASStore(cfg.CASDir())
	srv := httptest.NewServer(httpapi.NewServer(cfg, store, cas, syncfeed.NewService(store)).Handler())
	defer srv.Close()

	res, err := http.Get(srv.URL + "/family/v1/sync/pull")
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 Fail-Closed when AuthTokens empty, got %d", res.StatusCode)
	}
}
