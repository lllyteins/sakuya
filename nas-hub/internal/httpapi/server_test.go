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
	cfg.Server.AuthTokens = map[string]string{"dev_husband": "tok-h"}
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
	srv := httptest.NewServer(httpapi.NewServer(cfg, store, cas, syncfeed.NewService(store)).Handler())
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

	// Review API requires auth (401 without token, 200 with ?token=)
	res5, _ := http.Get(srv.URL + "/api/review/faces")
	res5.Body.Close()
	if res5.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on unauthenticated /api/review/faces, got %d", res5.StatusCode)
	}
	res6, _ := http.Get(srv.URL + "/api/review/faces?token=tok-h")
	res6.Body.Close()
	if res6.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on ?token= /api/review/faces, got %d", res6.StatusCode)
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
