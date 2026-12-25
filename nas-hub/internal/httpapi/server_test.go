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
}
