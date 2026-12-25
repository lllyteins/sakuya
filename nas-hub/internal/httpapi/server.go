package httpapi

import (
	"context"
	"crypto/subtle"
	"database/sql"
	"embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

type ctxKey int

const ctxDeviceIDKey ctxKey = 1

//go:embed web/index.html
var reviewWebFS embed.FS

type Server struct {
	cfg   *config.Config
	store *storage.Store
	cas   *storage.CASStore
	feed  *syncfeed.Service
	mux   *http.ServeMux
}

func NewServer(cfg *config.Config, store *storage.Store, cas *storage.CASStore, feed *syncfeed.Service) *Server {
	s := &Server{
		cfg:   cfg,
		store: store,
		cas:   cas,
		feed:  feed,
		mux:   http.NewServeMux(),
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

	// Sync protocol endpoints (/family/v1/*) protected by device-bound Bearer token.
	s.mux.Handle("POST /family/v1/sync/handshake", s.requireAuth(http.HandlerFunc(s.handleHandshake)))
	s.mux.Handle("POST /family/v1/sync/push", s.requireAuth(http.HandlerFunc(s.handlePush)))
	s.mux.Handle("GET /family/v1/sync/pull", s.requireAuth(http.HandlerFunc(s.handlePull)))
	s.mux.Handle("PUT /family/v1/assets/{sha256}", s.requireAuth(http.HandlerFunc(s.handleAssetPut)))
	s.mux.Handle("GET /family/v1/assets/{sha256}", s.requireAuth(http.HandlerFunc(s.handleAssetGet)))
	s.mux.Handle("POST /family/v1/admin/import", s.requireAuth(http.HandlerFunc(s.handleAdminImport)))

	modelsFS := http.StripPrefix("/family/v1/static/models/", http.FileServer(http.Dir(s.cfg.Storage.ModelsStaticDir)))
	vpFS := http.StripPrefix("/family/v1/static/voicepacks/", http.FileServer(http.Dir(s.cfg.VoicepacksStaticDir())))
	s.mux.Handle("GET /family/v1/static/models/", s.requireAuth(modelsFS))
	s.mux.Handle("GET /family/v1/static/voicepacks/", s.requireAuth(vpFS))

	// LAN-local embedded review micro-page (:8090); APIs require Bearer or ?token= auth.
	s.mux.HandleFunc("GET /", s.handleReviewPage)
	s.mux.HandleFunc("GET /review", s.handleReviewPage)
	s.mux.Handle("GET /api/review/faces", s.requireAuth(http.HandlerFunc(s.handleReviewFaces)))
	s.mux.Handle("POST /api/review/faces/{id}/toggle", s.requireAuth(http.HandlerFunc(s.handleReviewFaceToggle)))
	s.mux.Handle("GET /api/review/voicepacks", s.requireAuth(http.HandlerFunc(s.handleReviewVoicepacks)))
}

func (s *Server) requireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(s.cfg.Server.AuthTokens) == 0 {
			next.ServeHTTP(w, r)
			return
		}
		var token string
		if hdr := r.Header.Get("Authorization"); strings.HasPrefix(hdr, "Bearer ") {
			token = strings.TrimPrefix(hdr, "Bearer ")
		} else if qtok := r.URL.Query().Get("token"); qtok != "" {
			// Allows browser <audio> tags on LAN :8090 review page to authenticate.
			token = qtok
		}
		if token == "" {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "missing bearer token"})
			return
		}
		var matchedDevice string
		for devID, expected := range s.cfg.Server.AuthTokens {
			if expected != "" && subtle.ConstantTimeCompare([]byte(token), []byte(expected)) == 1 {
				matchedDevice = devID
				break
			}
		}
		if matchedDevice == "" {
			writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "invalid token"})
			return
		}
		ctx := context.WithValue(r.Context(), ctxDeviceIDKey, matchedDevice)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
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
	resp, err := s.feed.Handshake(r.Context(), req)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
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
	resp, err := s.feed.Push(r.Context(), req)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePull(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	var sinceRev int64
	if raw := q.Get("since_rev"); raw != "" {
		v, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid since_rev"})
			return
		}
		sinceRev = v
	}
	var scopes []string
	if raw := strings.TrimSpace(q.Get("scopes")); raw != "" {
		for _, sc := range strings.Split(raw, ",") {
			if t := strings.TrimSpace(sc); t != "" {
				scopes = append(scopes, t)
			}
		}
	}
	resp, err := s.feed.Pull(r.Context(), sinceRev, scopes)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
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
			AnchorID       string  `json:"anchor_id"`
			PersonID       string  `json:"person_id"`
			DisplayName    string  `json:"display_name"`
			AgeStageTag    *string `json:"age_stage_tag,omitempty"`
			EmbeddingF32B64 string `json:"embedding_f32_b64"`
			CreatedAtMs    int64   `json:"created_at_ms"`
			Active         int     `json:"active"`
		} `json:"face_anchors"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return
	}
	nowMs := time.Now().UnixMilli()
	cardsImported := 0
	for _, c := range req.Cards {
		if ok, err := s.feed.UpsertMemoryCard(r.Context(), c); err == nil && ok {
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
			if _, err := tx.ExecContext(r.Context(), `
				INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
				VALUES (?, ?, ?, ?, ?, ?, 1, ?)
				ON CONFLICT(term) DO UPDATE SET
					wrong_aliases = excluded.wrong_aliases,
					logit_boost = MAX(lexicon_entries.logit_boost, excluded.logit_boost),
					hit_count = lexicon_entries.hit_count + 1,
					updated_at_ms = excluded.updated_at_ms`,
				l.Term, scope, cat, l.PinyinNorm, aliases, boost, nowMs); err != nil {
				return err
			}
			lexImported++
		}
		for _, f := range req.FaceAnchors {
			raw, err := base64.StdEncoding.DecodeString(f.EmbeddingF32B64)
			if err != nil || len(raw) != 512*4 {
				continue
			}
			ts := f.CreatedAtMs
			if ts == 0 {
				ts = nowMs
			}
			if _, err := tx.ExecContext(r.Context(), `
				INSERT INTO face_anchors(anchor_id, person_id, display_name, age_stage_tag, embedding_f32, created_at_ms, active)
				VALUES (?, ?, ?, ?, ?, ?, ?)
				ON CONFLICT(anchor_id) DO UPDATE SET
					display_name = excluded.display_name,
					age_stage_tag = excluded.age_stage_tag,
					embedding_f32 = excluded.embedding_f32,
					active = excluded.active`,
				f.AnchorID, f.PersonID, f.DisplayName, f.AgeStageTag, raw, ts, f.Active); err != nil {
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
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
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
	qtok := r.URL.Query().Get("token")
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
				url := "/family/v1/static/voicepacks/" + e.Name() + "/preview.wav"
				if qtok != "" {
					url += "?token=" + qtok
				}
				info.PreviewWav = url
			}
			out = append(out, info)
		}
	}
	writeJSON(w, http.StatusOK, out)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}
