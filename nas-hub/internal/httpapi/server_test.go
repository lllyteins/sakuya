package httpapi_test

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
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

func buildVoicepackArchive(t *testing.T, files map[string][]byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, data := range files {
		hdr := &tar.Header{Name: name, Mode: 0o644, Size: int64(len(data)), Typeflag: tar.TypeReg}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestAdminImportScopeAndVoicepackUpload(t *testing.T) {
	dir := t.TempDir()
	cfg := config.Default()
	cfg.Server.ReviewPasscode = "lan-pass-2026"
	cfg.Server.AuthTokens = map[string]config.DeviceAuth{
		"dev_husband":  {Token: "tok-h", AllowedScopes: []string{"real:family", "real:husband"}},
		"dev_wife":     {Token: "tok-w", AllowedScopes: []string{"real:family", "real:wife"}},
		"dev_nofamily": {Token: "tok-nf", AllowedScopes: []string{"real:husband"}},
	}
	cfg.Storage.HotSSDDir = filepath.Join(dir, "hot")
	cfg.Storage.ColdHDDDir = filepath.Join(dir, "cold")
	cfg.Storage.ModelsStaticDir = filepath.Join(dir, "models")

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

	// /family/v1/admin/import must reject cross-couple scopes before writing anything.
	importBody := `{
		"cards":[{"card_id":"wife-card","scope":"real:wife","kind":"fact","status":"current","current_basis_seq":1,"title":"私密","body_text":"老婆的秘密","keywords_json":"[]","evidence_json":"[]"}],
		"lexicon":[{"term":"私密词","scope":"real:wife","pinyin_norm":"simici"}]
	}`
	crossImport, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/import", bytes.NewReader([]byte(importBody)))
	crossImport.Header.Set("Authorization", "Bearer tok-h")
	crossRes, err := http.DefaultClient.Do(crossImport)
	if err != nil {
		t.Fatal(err)
	}
	crossRes.Body.Close()
	if crossRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-scope admin/import, got %d", crossRes.StatusCode)
	}
	var cardCount, lexCount int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM memory_cards WHERE card_id = 'wife-card'`).Scan(&cardCount)
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM lexicon_entries WHERE term = '私密词'`).Scan(&lexCount)
	if cardCount != 0 || lexCount != 0 {
		t.Fatalf("cross-scope import wrote rows: cards=%d lexicon=%d", cardCount, lexCount)
	}

	// Face anchors are family-scoped; a token without real:family must not write them.
	emb := base64.StdEncoding.EncodeToString(make([]byte, 512*4))
	faceBody := fmt.Sprintf(`{"face_anchors":[{"anchor_id":"face-1","person_id":"p-mom","display_name":"妈妈","embedding_f32_b64":%q,"created_at_ms":1,"active":1}]}`, emb)
	faceReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/import", bytes.NewReader([]byte(faceBody)))
	faceReq.Header.Set("Authorization", "Bearer tok-nf")
	faceRes, err := http.DefaultClient.Do(faceReq)
	if err != nil {
		t.Fatal(err)
	}
	faceRes.Body.Close()
	if faceRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on face_anchors import without real:family, got %d", faceRes.StatusCode)
	}
	var faceCount int
	_ = store.DB.QueryRow(`SELECT COUNT(*) FROM face_anchors WHERE anchor_id = 'face-1'`).Scan(&faceCount)
	if faceCount != 0 {
		t.Fatalf("out-of-scope import wrote face anchor rows: %d", faceCount)
	}

	// Upload a voicepack tar.gz to the admin endpoint.
	archive := buildVoicepackArchive(t, map[string][]byte{
		"manifest.json":       []byte(`{"speakerId":"mom","displayName":"妈妈","emotions":["neutral"]}`),
		"preview.wav":         []byte("RIFF-preview"),
		"neutral.safetensors": []byte("tensor-bytes"),
	})
	upReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/voicepacks/mom", bytes.NewReader(archive))
	upReq.Header.Set("Authorization", "Bearer tok-h")
	upReq.Header.Set("Content-Type", "application/gzip")
	upRes, err := http.DefaultClient.Do(upReq)
	if err != nil {
		t.Fatal(err)
	}
	var upBody map[string]any
	rawUp, _ := io.ReadAll(upRes.Body)
	_ = json.Unmarshal(rawUp, &upBody)
	upRes.Body.Close()
	if upRes.StatusCode != http.StatusOK || upBody["ok"] != true {
		t.Fatalf("expected voicepack upload 200, got %d %s", upRes.StatusCode, string(rawUp))
	}
	vpDir := filepath.Join(cfg.VoicepacksStaticDir(), "mom.voicepack")
	if _, err := os.Stat(filepath.Join(vpDir, "neutral.safetensors")); err != nil {
		t.Fatalf("voicepack file missing after upload: %v", err)
	}

	// The review API and static preview route must see the uploaded pack immediately.
	listReq, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/review/voicepacks", nil)
	listReq.Header.Set("Authorization", "Bearer tok-h")
	listRes, err := http.DefaultClient.Do(listReq)
	if err != nil {
		t.Fatal(err)
	}
	var list []struct {
		SpeakerID  string `json:"speaker_id"`
		PreviewWav string `json:"preview_wav"`
	}
	_ = json.NewDecoder(listRes.Body).Decode(&list)
	listRes.Body.Close()
	if listRes.StatusCode != http.StatusOK || len(list) != 1 || list[0].SpeakerID != "mom" || list[0].PreviewWav == "" {
		t.Fatalf("unexpected review voicepacks response: %d %+v", listRes.StatusCode, list)
	}
	prevReq, _ := http.NewRequest(http.MethodGet, srv.URL+list[0].PreviewWav, nil)
	prevReq.Header.Set("Authorization", "Bearer tok-h")
	prevRes, err := http.DefaultClient.Do(prevReq)
	if err != nil {
		t.Fatal(err)
	}
	prevBytes, _ := io.ReadAll(prevRes.Body)
	prevRes.Body.Close()
	if prevRes.StatusCode != http.StatusOK || string(prevBytes) != "RIFF-preview" {
		t.Fatalf("unexpected preview response: %d %q", prevRes.StatusCode, string(prevBytes))
	}

	// Unsafe archive path and unsafe speaker ID are rejected.
	unsafeArchive := buildVoicepackArchive(t, map[string][]byte{
		"manifest.json": []byte(`{"speakerId":"mom"}`),
		"../escape.sh":  []byte("nope"),
	})
	badReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/voicepacks/mom", bytes.NewReader(unsafeArchive))
	badReq.Header.Set("Authorization", "Bearer tok-h")
	badRes, err := http.DefaultClient.Do(badReq)
	if err != nil {
		t.Fatal(err)
	}
	badRes.Body.Close()
	if badRes.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for unsafe archive filename, got %d", badRes.StatusCode)
	}
	badIDReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/admin/voicepacks/bad.id", bytes.NewReader(archive))
	badIDReq.Header.Set("Authorization", "Bearer tok-h")
	badIDRes, err := http.DefaultClient.Do(badIDReq)
	if err != nil {
		t.Fatal(err)
	}
	badIDRes.Body.Close()
	if badIDRes.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for unsafe speaker_id, got %d", badIDRes.StatusCode)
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

func TestHTTPAPISyncHubIDReceiptsAndConflicts(t *testing.T) {
	dir := t.TempDir()
	cfg := config.Default()
	cfg.Server.AuthTokens = map[string]config.DeviceAuth{
		"dev_husband": {Token: "tok-h", AllowedScopes: []string{"real:family", "real:husband"}},
		"dev_wife":    {Token: "tok-w", AllowedScopes: []string{"real:family", "real:wife"}},
	}
	cfg.Storage.HotSSDDir = filepath.Join(dir, "hot")
	cfg.Storage.ColdHDDDir = filepath.Join(dir, "cold")
	cfg.Storage.ModelsStaticDir = filepath.Join(dir, "models")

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

	// 1. Initial handshake returns permanent hub_id.
	hsReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/handshake",
		bytes.NewReader([]byte(`{"device_id":"dev_husband","local_head_seq":0}`)))
	hsReq.Header.Set("Authorization", "Bearer tok-h")
	hsRes, err := http.DefaultClient.Do(hsReq)
	if err != nil {
		t.Fatal(err)
	}
	var hsBody syncfeed.HandshakeResponse
	_ = json.NewDecoder(hsRes.Body).Decode(&hsBody)
	hsRes.Body.Close()
	if hsRes.StatusCode != http.StatusOK || len(hsBody.HubID) != 32 {
		t.Fatalf("expected 200 with 32-char hub_id, got %d %+v", hsRes.StatusCode, hsBody)
	}
	hubID := hsBody.HubID

	// 2. Push with matching expected_hub_id returns hub_id, confirmed_event_ids, acked_seq, accepted_count.
	evPayload := `{"text":"买奶粉"}`
	pushBodyBytes, _ := json.Marshal(syncfeed.PushRequest{
		ExpectedHubID: hubID,
		DeviceID:      "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID:    "dev_husband",
			Seq:         1,
			EventID:     "ev-http-1",
			Scope:       "real:family",
			Kind:        "voice_note",
			PayloadJSON: evPayload,
			CreatedAtMs: 1000,
		}},
	})
	pushReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/push", bytes.NewReader(pushBodyBytes))
	pushReq.Header.Set("Authorization", "Bearer tok-h")
	pushRes, err := http.DefaultClient.Do(pushReq)
	if err != nil {
		t.Fatal(err)
	}
	var pushResp syncfeed.PushResponse
	_ = json.NewDecoder(pushRes.Body).Decode(&pushResp)
	pushRes.Body.Close()
	if pushRes.StatusCode != http.StatusOK || pushResp.HubID != hubID || pushResp.AckedSeq != 1 || pushResp.AcceptedCount != 1 {
		t.Fatalf("unexpected push resp: status=%d body=%+v", pushRes.StatusCode, pushResp)
	}
	if len(pushResp.ConfirmedEventIDs) != 1 || pushResp.ConfirmedEventIDs[0] != "ev-http-1" {
		t.Fatalf("unexpected confirmed_event_ids: %+v", pushResp.ConfirmedEventIDs)
	}

	// 3. Handshake with receipt_checks returns positive seq for known and explicit 0 for unknown.
	rcReqBytes, _ := json.Marshal(syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: hubID,
		ReceiptChecks: []syncfeed.ReceiptCheck{
			{EventID: "ev-http-1", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(evPayload)},
			{EventID: "ev-http-missing", Scope: "real:family", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(`{}`)},
		},
	})
	rcReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/handshake", bytes.NewReader(rcReqBytes))
	rcReq.Header.Set("Authorization", "Bearer tok-h")
	rcRes, err := http.DefaultClient.Do(rcReq)
	if err != nil {
		t.Fatal(err)
	}
	rawRC, _ := io.ReadAll(rcRes.Body)
	rcRes.Body.Close()
	if rcRes.StatusCode != http.StatusOK {
		t.Fatalf("receipt check handshake failed: %d %s", rcRes.StatusCode, string(rawRC))
	}
	var rawMap map[string]any
	_ = json.Unmarshal(rawRC, &rawMap)
	receiptsMap, _ := rawMap["receipts"].(map[string]any)
	if receiptsMap["ev-http-1"] != float64(1) {
		t.Fatalf("expected ev-http-1 receipt=1, got %v", receiptsMap)
	}
	missingVal, hasMissing := receiptsMap["ev-http-missing"]
	if !hasMissing || missingVal != float64(0) {
		t.Fatalf("expected ev-http-missing explicitly 0 in JSON, got %s", string(rawRC))
	}

	// 4. Cross-scope receipt_check must return 403 Forbidden.
	crossRCBytes, _ := json.Marshal(syncfeed.HandshakeRequest{
		DeviceID:      "dev_husband",
		ExpectedHubID: hubID,
		ReceiptChecks: []syncfeed.ReceiptCheck{
			{EventID: "ev-wife-secret", Scope: "real:wife", Kind: "voice_note", PayloadSHA256: syncfeed.PayloadSHA256(`{}`)},
		},
	})
	crossRCReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/handshake", bytes.NewReader(crossRCBytes))
	crossRCReq.Header.Set("Authorization", "Bearer tok-h")
	crossRCRes, err := http.DefaultClient.Do(crossRCReq)
	if err != nil {
		t.Fatal(err)
	}
	crossRCRes.Body.Close()
	if crossRCRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-scope receipt_checks, got %d", crossRCRes.StatusCode)
	}

	// 5. Conflicting payload on same event_id returns 409 Conflict.
	conflictBytes, _ := json.Marshal(syncfeed.PushRequest{
		ExpectedHubID: hubID,
		DeviceID:      "dev_husband",
		Events: []syncfeed.RawEvent{{
			DeviceID: "dev_husband", Seq: 1, EventID: "ev-http-1", Scope: "real:family", Kind: "voice_note",
			PayloadJSON: `{"text":"篡改"}`, CreatedAtMs: 1000,
		}},
	})
	conflictReq, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/push", bytes.NewReader(conflictBytes))
	conflictReq.Header.Set("Authorization", "Bearer tok-h")
	conflictRes, err := http.DefaultClient.Do(conflictReq)
	if err != nil {
		t.Fatal(err)
	}
	conflictRes.Body.Close()
	if conflictRes.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 on conflicting event push, got %d", conflictRes.StatusCode)
	}

	// 6. Wrong expected_hub_id rejected with 409 on Handshake, Push, and Pull.
	wrongHub := "00000000000000000000000000000000"
	if wrongHub == hubID {
		wrongHub = "ffffffffffffffffffffffffffffffff"
	}
	wrongHS, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/handshake",
		bytes.NewReader([]byte(fmt.Sprintf(`{"device_id":"dev_husband","expected_hub_id":%q}`, wrongHub))))
	wrongHS.Header.Set("Authorization", "Bearer tok-h")
	wrongHSRes, _ := http.DefaultClient.Do(wrongHS)
	wrongHSRes.Body.Close()
	if wrongHSRes.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 on wrong hub handshake, got %d", wrongHSRes.StatusCode)
	}

	wrongPush, _ := http.NewRequest(http.MethodPost, srv.URL+"/family/v1/sync/push",
		bytes.NewReader([]byte(fmt.Sprintf(`{"device_id":"dev_husband","expected_hub_id":%q,"events":[]}`, wrongHub))))
	wrongPush.Header.Set("Authorization", "Bearer tok-h")
	wrongPushRes, _ := http.DefaultClient.Do(wrongPush)
	wrongPushRes.Body.Close()
	if wrongPushRes.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 on wrong hub push, got %d", wrongPushRes.StatusCode)
	}

	wrongPull, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/sync/pull?expected_hub_id="+wrongHub, nil)
	wrongPull.Header.Set("Authorization", "Bearer tok-h")
	wrongPullRes, _ := http.DefaultClient.Do(wrongPull)
	wrongPullRes.Body.Close()
	if wrongPullRes.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 on wrong hub pull, got %d", wrongPullRes.StatusCode)
	}

	// 7. Pull with matching expected_hub_id returns 200 with hub_id.
	okPull, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/sync/pull?expected_hub_id="+hubID, nil)
	okPull.Header.Set("Authorization", "Bearer tok-h")
	okPullRes, err := http.DefaultClient.Do(okPull)
	if err != nil {
		t.Fatal(err)
	}
	var pullResp syncfeed.PullResponse
	_ = json.NewDecoder(okPullRes.Body).Decode(&pullResp)
	okPullRes.Body.Close()
	if okPullRes.StatusCode != http.StatusOK || pullResp.HubID != hubID {
		t.Fatalf("expected 200 with hub_id=%q on pull, got %d %+v", hubID, okPullRes.StatusCode, pullResp)
	}

	// 8. Negative since_rev rejected with 400.
	negPull, _ := http.NewRequest(http.MethodGet, srv.URL+"/family/v1/sync/pull?since_rev=-5", nil)
	negPull.Header.Set("Authorization", "Bearer tok-h")
	negPullRes, _ := http.DefaultClient.Do(negPull)
	negPullRes.Body.Close()
	if negPullRes.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on negative since_rev, got %d", negPullRes.StatusCode)
	}
}
