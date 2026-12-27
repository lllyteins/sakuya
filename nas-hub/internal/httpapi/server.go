package httpapi

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"database/sql"
	"embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

var (
	voicepackSpeakerIDRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)
	voicepackFileNameRe  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)
)

const (
	maxVoicepackArchiveBytes = 256 << 20
	maxVoicepackFileBytes    = 64 << 20
	maxVoicepackFiles        = 32
)

type ctxKey int

const (
	ctxDeviceIDKey      ctxKey = 1
	ctxAllowedScopesKey ctxKey = 2
	reviewCookieName           = "fp_review_session"
	reviewSessionTTL           = 12 * time.Hour
)

//go:embed web/index.html
var reviewWebFS embed.FS

type Server struct {
	cfg        *config.Config
	store      *storage.Store
	cas        *storage.CASStore
	feed       *syncfeed.Service
	mux        *http.ServeMux
	sessionMu  sync.RWMutex
	reviewSess map[string]time.Time
}

func NewServer(cfg *config.Config, store *storage.Store, cas *storage.CASStore, feed *syncfeed.Service) *Server {
	s := &Server{
		cfg:        cfg,
		store:      store,
		cas:        cas,
		feed:       feed,
		mux:        http.NewServeMux(),
		reviewSess: map[string]time.Time{},
	}
	s.registerRoutes()
	return s
}

func (s *Server) Handler() http.Handler {
	return s.mux
}

func (s *Server) registerRoutes() {
	s.mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
	})

	// Sync protocol endpoints (/family/v1/*) protected by device-bound Bearer token + scope ACL.
	s.mux.Handle("POST /family/v1/sync/handshake", s.requireAuth(http.HandlerFunc(s.handleHandshake)))
	s.mux.Handle("POST /family/v1/sync/push", s.requireAuth(http.HandlerFunc(s.handlePush)))
	s.mux.Handle("GET /family/v1/sync/pull", s.requireAuth(http.HandlerFunc(s.handlePull)))
	s.mux.Handle("PUT /family/v1/assets/{sha256}", s.requireAuth(http.HandlerFunc(s.handleAssetPut)))
	s.mux.Handle("GET /family/v1/assets/{sha256}", s.requireAuth(http.HandlerFunc(s.handleAssetGet)))
	s.mux.Handle("POST /family/v1/admin/import", s.requireAuth(http.HandlerFunc(s.handleAdminImport)))
	s.mux.Handle("POST /family/v1/admin/voicepacks/{speaker_id}", s.requireAuth(http.HandlerFunc(s.handleAdminVoicepackPut)))

	modelsFS := http.StripPrefix("/family/v1/static/models/", http.FileServer(http.Dir(s.cfg.Storage.ModelsStaticDir)))
	vpFS := http.StripPrefix("/family/v1/static/voicepacks/", http.FileServer(http.Dir(s.cfg.VoicepacksStaticDir())))
	s.mux.Handle("GET /family/v1/static/models/", s.requireAuth(modelsFS))
	// Voicepacks accept Bearer token (iOS sync) OR HttpOnly review cookie (browser <audio> preview).
	s.mux.Handle("GET /family/v1/static/voicepacks/", s.requireReviewAuth(vpFS))

	// LAN-local embedded review micro-page (:8090); authenticated via HttpOnly session cookie or Bearer token.
	s.mux.HandleFunc("GET /", s.handleReviewPage)
	s.mux.HandleFunc("GET /review", s.handleReviewPage)
	s.mux.HandleFunc("POST /api/review/login", s.handleReviewLogin)
	s.mux.Handle("GET /api/review/faces", s.requireReviewAuth(http.HandlerFunc(s.handleReviewFaces)))
	s.mux.Handle("POST /api/review/faces/{id}/toggle", s.requireReviewAuth(http.HandlerFunc(s.handleReviewFaceToggle)))
	s.mux.Handle("GET /api/review/voicepacks", s.requireReviewAuth(http.HandlerFunc(s.handleReviewVoicepacks)))
}

func (s *Server) matchBearerToken(token string) (string, []string) {
	if token == "" {
		return "", nil
	}
	for devID, auth := range s.cfg.Server.AuthTokens {
		if auth.Token != "" && subtle.ConstantTimeCompare([]byte(token), []byte(auth.Token)) == 1 {
			return devID, auth.EffectiveScopes(devID)
		}
	}
	return "", nil
}

// requireAuth is strictly Fail-Closed (P0-5): empty AuthTokens returns 503, never unauthenticated access.
func (s *Server) requireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(s.cfg.Server.AuthTokens) == 0 {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "server auth_tokens not configured"})
			return
		}
		hdr := r.Header.Get("Authorization")
		if !strings.HasPrefix(hdr, "Bearer ") {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "missing bearer token"})
			return
		}
		token := strings.TrimPrefix(hdr, "Bearer ")
		matchedDevice, allowedScopes := s.matchBearerToken(token)
		if matchedDevice == "" {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid token"})
			return
		}
		ctx := context.WithValue(r.Context(), ctxDeviceIDKey, matchedDevice)
		ctx = context.WithValue(ctx, ctxAllowedScopesKey, allowedScopes)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func (s *Server) requireReviewAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(s.cfg.Server.AuthTokens) == 0 && s.cfg.Server.ReviewPasscode == "" {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "server auth not configured"})
			return
		}
		if hdr := r.Header.Get("Authorization"); strings.HasPrefix(hdr, "Bearer ") {
			if dev, scopes := s.matchBearerToken(strings.TrimPrefix(hdr, "Bearer ")); dev != "" {
				ctx := context.WithValue(r.Context(), ctxDeviceIDKey, dev)
				ctx = context.WithValue(ctx, ctxAllowedScopesKey, scopes)
				next.ServeHTTP(w, r.WithContext(ctx))
				return
			}
		}
		if c, err := r.Cookie(reviewCookieName); err == nil && s.validateReviewSession(c.Value) {
			next.ServeHTTP(w, r)
			return
		}
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "review login required"})
	})
}

func (s *Server) validateReviewSession(sid string) bool {
	if sid == "" {
		return false
	}
	s.sessionMu.RLock()
	exp, ok := s.reviewSess[sid]
	s.sessionMu.RUnlock()
	if !ok || time.Now().After(exp) {
		return false
	}
	return true
}

func (s *Server) handleReviewLogin(w http.ResponseWriter, r *http.Request) {
	if len(s.cfg.Server.AuthTokens) == 0 && s.cfg.Server.ReviewPasscode == "" {
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "server auth not configured"})
		return
	}
	var req struct {
		Passcode string `json:"passcode"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Passcode == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "passcode required"})
		return
	}
	authed := false
	if s.cfg.Server.ReviewPasscode != "" {
		authed = subtle.ConstantTimeCompare([]byte(req.Passcode), []byte(s.cfg.Server.ReviewPasscode)) == 1
	} else {
		dev, _ := s.matchBearerToken(req.Passcode)
		authed = dev != ""
	}
	if !authed {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid passcode"})
		return
	}
	var raw [24]byte
	_, _ = rand.Read(raw[:])
	sid := hex.EncodeToString(raw[:])
	s.sessionMu.Lock()
	s.reviewSess[sid] = time.Now().Add(reviewSessionTTL)
	s.sessionMu.Unlock()
	http.SetCookie(w, &http.Cookie{
		Name:     reviewCookieName,
		Value:    sid,
		Path:     "/",
		HttpOnly: true,
		SameSite: http.SameSiteStrictMode,
		MaxAge:   int(reviewSessionTTL.Seconds()),
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func scopeAllowed(scope string, allowed []string) bool {
	for _, a := range allowed {
		if a == scope {
			return true
		}
	}
	return false
}

func (s *Server) handleHandshake(w http.ResponseWriter, r *http.Request) {
	var req syncfeed.HandshakeRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return
	}
	if authed, _ := r.Context().Value(ctxDeviceIDKey).(string); authed != "" && req.DeviceID != authed {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "device_id does not match token"})
		return
	}
	allowed, _ := r.Context().Value(ctxAllowedScopesKey).([]string)
	for _, chk := range req.ReceiptChecks {
		if chk.Scope != "" && !scopeAllowed(chk.Scope, allowed) {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
			return
		}
	}
	resp, err := s.feed.Handshake(r.Context(), req)
	if err != nil {
		status := http.StatusBadRequest
		switch {
		case errors.Is(err, syncfeed.ErrScopeDenied):
			status = http.StatusForbidden
		case errors.Is(err, syncfeed.ErrHubMismatch):
			status = http.StatusConflict
		}
		writeJSON(w, status, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePush(w http.ResponseWriter, r *http.Request) {
	var req syncfeed.PushRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return
	}
	if authed, _ := r.Context().Value(ctxDeviceIDKey).(string); authed != "" && req.DeviceID != authed {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "device_id does not match token"})
		return
	}
	allowed, _ := r.Context().Value(ctxAllowedScopesKey).([]string)
	for _, ev := range req.Events {
		if !scopeAllowed(ev.Scope, allowed) {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
			return
		}
		if ev.Kind == "face_anchor_upsert" && (ev.Scope != "real:family" || !scopeAllowed("real:family", allowed)) {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "face_anchor_upsert requires real:family scope"})
			return
		}
	}
	resp, err := s.feed.Push(r.Context(), req)
	if err != nil {
		status := http.StatusBadRequest
		switch {
		case errors.Is(err, syncfeed.ErrScopeDenied):
			status = http.StatusForbidden
		case errors.Is(err, syncfeed.ErrHubMismatch), errors.Is(err, syncfeed.ErrEventConflict):
			status = http.StatusConflict
		}
		writeJSON(w, status, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePull(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	var sinceRev int64
	if raw := q.Get("since_rev"); raw != "" {
		v, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || v < 0 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid since_rev"})
			return
		}
		sinceRev = v
	}
	expectedHubID := strings.TrimSpace(q.Get("expected_hub_id"))
	if expectedHubID == "" {
		expectedHubID = strings.TrimSpace(r.Header.Get("X-Expected-Hub-ID"))
	}
	allowed, _ := r.Context().Value(ctxAllowedScopesKey).([]string)
	var scopes []string
	if raw := strings.TrimSpace(q.Get("scopes")); raw != "" {
		for _, sc := range strings.Split(raw, ",") {
			if t := strings.TrimSpace(sc); t != "" {
				if !scopeAllowed(t, allowed) {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
					return
				}
				scopes = append(scopes, t)
			}
		}
	}
	// Empty scopes query defaults strictly to the device's allowed_scopes (never full-table dump).
	if len(scopes) == 0 {
		scopes = allowed
	}
	resp, err := s.feed.PullWithExpectedHub(r.Context(), sinceRev, scopes, expectedHubID)
	if err != nil {
		status := http.StatusInternalServerError
		switch {
		case errors.Is(err, syncfeed.ErrHubMismatch):
			status = http.StatusConflict
		case errors.Is(err, syncfeed.ErrInvalidRequest):
			status = http.StatusBadRequest
		}
		writeJSON(w, status, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAssetPut(w http.ResponseWriter, r *http.Request) {
	hash := r.PathValue("sha256")
	alreadyExists, size, err := s.cas.Put(hash, r.Body)
	if err != nil {
		if errors.Is(err, storage.ErrInvalidHash) || errors.Is(err, storage.ErrHashMismatch) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	if alreadyExists {
		writeJSON(w, http.StatusOK, map[string]any{"status": "AlreadyExists", "sha256": hash, "size": size})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"status": "Created", "sha256": hash, "size": size})
}

func (s *Server) handleAssetGet(w http.ResponseWriter, r *http.Request) {
	hash := r.PathValue("sha256")
	f, err := s.cas.Open(hash)
	if err != nil {
		if errors.Is(err, storage.ErrInvalidHash) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if os.IsNotExist(err) {
			http.NotFound(w, r)
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	http.ServeContent(w, r, hash, st.ModTime(), f)
}

func (s *Server) handleReviewPage(w http.ResponseWriter, r *http.Request) {
	data, err := reviewWebFS.ReadFile("web/index.html")
	if err != nil {
		http.Error(w, "missing review page", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = w.Write(data)
}

func (s *Server) handleReviewFaces(w http.ResponseWriter, r *http.Request) {
	rows, err := s.store.DB.QueryContext(r.Context(), `
		SELECT anchor_id, person_id, display_name, age_stage_tag, created_at_ms, active
		FROM face_anchors ORDER BY created_at_ms DESC`)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	defer rows.Close()
	type faceRow struct {
		AnchorID    string  `json:"anchor_id"`
		PersonID    string  `json:"person_id"`
		DisplayName string  `json:"display_name"`
		AgeStageTag *string `json:"age_stage_tag,omitempty"`
		CreatedAtMs int64   `json:"created_at_ms"`
		Active      int     `json:"active"`
	}
	out := []faceRow{}
	for rows.Next() {
		var f faceRow
		if err := rows.Scan(&f.AnchorID, &f.PersonID, &f.DisplayName, &f.AgeStageTag, &f.CreatedAtMs, &f.Active); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		out = append(out, f)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleAdminImport(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Cards       []syncfeed.MemoryCard   `json:"cards"`
		Lexicon     []syncfeed.LexiconEntry `json:"lexicon"`
		FaceAnchors []struct {
			AnchorID        string  `json:"anchor_id"`
			PersonID        string  `json:"person_id"`
			DisplayName     string  `json:"display_name"`
			AgeStageTag     *string `json:"age_stage_tag,omitempty"`
			EmbeddingF32B64 string  `json:"embedding_f32_b64"`
			CreatedAtMs     int64   `json:"created_at_ms"`
			Active          *int    `json:"active"`
		} `json:"face_anchors"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return
	}
	allowed, _ := r.Context().Value(ctxAllowedScopesKey).([]string)
	for i := range req.Cards {
		if strings.TrimSpace(req.Cards[i].Scope) == "" {
			req.Cards[i].Scope = "real:family"
		}
		if !scopeAllowed(req.Cards[i].Scope, allowed) {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
			return
		}
	}
	for i := range req.Lexicon {
		if req.Lexicon[i].Term == "" || req.Lexicon[i].PinyinNorm == "" {
			continue
		}
		if strings.TrimSpace(req.Lexicon[i].Scope) == "" {
			req.Lexicon[i].Scope = "real:family"
		}
		if !scopeAllowed(req.Lexicon[i].Scope, allowed) {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
			return
		}
	}
	if len(req.FaceAnchors) > 0 && !scopeAllowed("real:family", allowed) {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
		return
	}
	nowMs := time.Now().UnixMilli()
	cardsImported := 0
	for _, c := range req.Cards {
		ok, err := s.feed.UpsertMemoryCard(r.Context(), c)
		if err != nil {
			status := http.StatusBadRequest
			if errors.Is(err, syncfeed.ErrScopeDenied) {
				status = http.StatusForbidden
			}
			writeJSON(w, status, map[string]string{"error": err.Error()})
			return
		}
		if ok {
			cardsImported++
		}
	}
	lexImported, facesImported := 0, 0
	err := s.store.WithWriteTx(r.Context(), func(tx *sql.Tx) error {
		for _, l := range req.Lexicon {
			if l.Term == "" || l.PinyinNorm == "" {
				continue
			}
			scope := l.Scope
			if scope == "" {
				scope = "real:family"
			}
			var existingScope string
			if err := tx.QueryRowContext(r.Context(), `SELECT scope FROM lexicon_entries WHERE term = ?`, l.Term).Scan(&existingScope); err != nil && !errors.Is(err, sql.ErrNoRows) {
				return err
			} else if err == nil && existingScope != "" && existingScope != scope {
				return fmt.Errorf("%w for lexicon %s: %s -> %s", syncfeed.ErrScopeDenied, l.Term, existingScope, scope)
			}
			cat := l.Category
			if cat == "" {
				cat = "custom"
			}
			aliases := l.WrongAliases
			if aliases == "" {
				aliases = "[]"
			}
			boost := l.LogitBoost
			if boost <= 0 {
				boost = 2.0
			}
			ts := l.UpdatedAtMs
			if ts == 0 {
				ts = nowMs
			}
			if _, err := tx.ExecContext(r.Context(), `
				INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
				VALUES (?, ?, ?, ?, ?, ?, 1, ?)
				ON CONFLICT(term) DO UPDATE SET
					category = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.category ELSE lexicon_entries.category END,
					pinyin_norm = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.pinyin_norm ELSE lexicon_entries.pinyin_norm END,
					wrong_aliases = CASE WHEN excluded.updated_at_ms >= lexicon_entries.updated_at_ms THEN excluded.wrong_aliases ELSE lexicon_entries.wrong_aliases END,
					logit_boost = MAX(lexicon_entries.logit_boost, excluded.logit_boost),
					hit_count = lexicon_entries.hit_count + 1,
					updated_at_ms = MAX(lexicon_entries.updated_at_ms, excluded.updated_at_ms)
				WHERE lexicon_entries.scope = excluded.scope`,
				l.Term, scope, cat, l.PinyinNorm, aliases, boost, ts); err != nil {
				return err
			}
			lexImported++
		}
		for _, f := range req.FaceAnchors {
			if f.AnchorID == "" || f.PersonID == "" {
				continue
			}
			raw, err := base64.StdEncoding.DecodeString(f.EmbeddingF32B64)
			if err != nil || len(raw) != 512*4 {
				continue
			}
			ts := f.CreatedAtMs
			if ts == 0 {
				ts = nowMs
			}
			active := 1
			if f.Active != nil && *f.Active == 0 {
				active = 0
			}
			if _, err := tx.ExecContext(r.Context(), `
				INSERT INTO face_anchors(anchor_id, person_id, display_name, age_stage_tag, embedding_f32, created_at_ms, active)
				VALUES (?, ?, ?, ?, ?, ?, ?)
				ON CONFLICT(anchor_id) DO UPDATE SET
					display_name = excluded.display_name,
					age_stage_tag = excluded.age_stage_tag,
					embedding_f32 = excluded.embedding_f32,
					active = excluded.active`,
				f.AnchorID, f.PersonID, f.DisplayName, f.AgeStageTag, raw, ts, active); err != nil {
				return err
			}
			facesImported++
		}
		if lexImported > 0 || facesImported > 0 {
			_, err := s.store.BumpKBRevisionTx(r.Context(), tx)
			return err
		}
		return nil
	})
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, syncfeed.ErrScopeDenied) {
			status = http.StatusForbidden
		}
		writeJSON(w, status, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]int{
		"cards_imported":   cardsImported,
		"lexicon_imported": lexImported,
		"faces_imported":   facesImported,
	})
}

func (s *Server) handleReviewFaceToggle(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	err := s.store.WithWriteTx(r.Context(), func(tx *sql.Tx) error {
		if _, err := tx.ExecContext(r.Context(), `UPDATE face_anchors SET active = CASE WHEN active = 1 THEN 0 ELSE 1 END WHERE anchor_id = ?`, id); err != nil {
			return err
		}
		_, err := s.store.BumpKBRevisionTx(r.Context(), tx)
		return err
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "anchor_id": id})
}

func (s *Server) handleReviewVoicepacks(w http.ResponseWriter, r *http.Request) {
	vpDir := s.cfg.VoicepacksStaticDir()
	entries, err := os.ReadDir(vpDir)
	type vpInfo struct {
		SpeakerID   string   `json:"speaker_id"`
		DisplayName string   `json:"display_name"`
		Emotions    []string `json:"emotions"`
		PreviewWav  string   `json:"preview_wav,omitempty"`
	}
	out := []vpInfo{}
	if err != nil {
		writeJSON(w, http.StatusOK, out)
		return
	}
	for _, e := range entries {
		if !e.IsDir() || !strings.HasSuffix(e.Name(), ".voicepack") {
			continue
		}
		mPath := filepath.Join(vpDir, e.Name(), "manifest.json")
		raw, err := os.ReadFile(mPath)
		if err != nil {
			continue
		}
		var m struct {
			SpeakerID   string   `json:"speakerId"`
			DisplayName string   `json:"displayName"`
			Emotions    []string `json:"emotions"`
		}
		if json.Unmarshal(raw, &m) == nil {
			info := vpInfo{SpeakerID: m.SpeakerID, DisplayName: m.DisplayName, Emotions: m.Emotions}
			if _, err := os.Stat(filepath.Join(vpDir, e.Name(), "preview.wav")); err == nil {
				info.PreviewWav = "/family/v1/static/voicepacks/" + e.Name() + "/preview.wav"
			}
			out = append(out, info)
		}
	}
	writeJSON(w, http.StatusOK, out)
}

func voicepackAllowedFileName(name string) bool {
	if name == "manifest.json" || name == "preview.wav" {
		return true
	}
	return strings.HasSuffix(name, ".safetensors")
}

// handleAdminVoicepackPut accepts a tar.gz archive of one .voicepack directory and
// atomically installs it under VoicepacksStaticDir()/<speaker_id>.voicepack so the
// :8090 review page and phone downloads can serve it immediately.
func (s *Server) handleAdminVoicepackPut(w http.ResponseWriter, r *http.Request) {
	allowed, _ := r.Context().Value(ctxAllowedScopesKey).([]string)
	if !scopeAllowed("real:family", allowed) {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "scope not allowed for device"})
		return
	}
	speakerID := r.PathValue("speaker_id")
	if !voicepackSpeakerIDRe.MatchString(speakerID) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid speaker_id"})
		return
	}
	gz, err := gzip.NewReader(http.MaxBytesReader(w, r.Body, maxVoicepackArchiveBytes))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid gzip archive"})
		return
	}
	defer gz.Close()

	root := s.cfg.VoicepacksStaticDir()
	if err := os.MkdirAll(root, 0o755); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	tmpDir, err := os.MkdirTemp(root, ".upload-"+speakerID+"-*")
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.RemoveAll(tmpDir)
		}
	}()

	tr := tar.NewReader(gz)
	seen := map[string]bool{}
	var files []string
	var totalBytes int64
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid tar archive"})
			return
		}
		if hdr.Typeflag == tar.TypeDir {
			continue
		}
		if hdr.Typeflag != tar.TypeReg && hdr.Typeflag != tar.TypeRegA {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "unsupported tar entry"})
			return
		}
		name := hdr.Name
		if name == "." || name == ".." || strings.ContainsAny(name, `/\`) ||
			!voicepackFileNameRe.MatchString(name) || !voicepackAllowedFileName(name) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "unsafe or unsupported voicepack filename"})
			return
		}
		if seen[name] {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "duplicate voicepack filename"})
			return
		}
		if len(files) >= maxVoicepackFiles || hdr.Size < 0 || hdr.Size > maxVoicepackFileBytes {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "voicepack archive too large"})
			return
		}
		totalBytes += hdr.Size
		if totalBytes > maxVoicepackArchiveBytes {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "voicepack archive too large"})
			return
		}
		dst := filepath.Join(tmpDir, name)
		f, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_EXCL, 0o644)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		written, copyErr := io.Copy(f, io.LimitReader(tr, maxVoicepackFileBytes+1))
		closeErr := f.Close()
		if copyErr != nil || closeErr != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "failed writing voicepack file"})
			return
		}
		if written != hdr.Size || written > maxVoicepackFileBytes {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "voicepack entry size mismatch"})
			return
		}
		seen[name] = true
		files = append(files, name)
	}
	if !seen["manifest.json"] {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "manifest.json is required"})
		return
	}
	rawManifest, err := os.ReadFile(filepath.Join(tmpDir, "manifest.json"))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	var manifest struct {
		SpeakerID string `json:"speakerId"`
	}
	if err := json.Unmarshal(rawManifest, &manifest); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid manifest.json"})
		return
	}
	if manifest.SpeakerID != "" && manifest.SpeakerID != speakerID {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "manifest speakerId mismatch"})
		return
	}

	target := filepath.Join(root, speakerID+".voicepack")
	backup := ""
	if _, err := os.Stat(target); err == nil {
		backup = target + ".bak-" + strconv.FormatInt(time.Now().UnixNano(), 10)
		if err := os.Rename(target, backup); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
	}
	if err := os.Rename(tmpDir, target); err != nil {
		if backup != "" {
			_ = os.Rename(backup, target)
		}
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	cleanup = false
	if backup != "" {
		_ = os.RemoveAll(backup)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"speaker_id":  speakerID,
		"files":       files,
		"preview_url": "/family/v1/static/voicepacks/" + speakerID + ".voicepack/preview.wav",
	})
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
