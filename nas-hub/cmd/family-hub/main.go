package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/familypocket/nas-hub/internal/config"
	"github.com/familypocket/nas-hub/internal/distiller"
	"github.com/familypocket/nas-hub/internal/httpapi"
	"github.com/familypocket/nas-hub/internal/mcpgate"
	"github.com/familypocket/nas-hub/internal/storage"
	"github.com/familypocket/nas-hub/internal/syncfeed"
)

func main() {
	cfgPath := flag.String("config", os.Getenv("FAMILY_HUB_CONFIG"), "path to config.yaml")
	flag.Parse()

	cfg, err := config.Load(*cfgPath)
	if err != nil {
		log.Fatalf("load config: %v", err)
	}

	store, err := storage.Open(cfg.HotDBPath())
	if err != nil {
		log.Fatalf("open store: %v", err)
	}
	defer store.Close()

	cas, err := storage.NewCASStore(cfg.CASDir())
	if err != nil {
		log.Fatalf("init cas: %v", err)
	}
	_ = os.MkdirAll(cfg.Storage.ModelsStaticDir, 0o755)
	_ = os.MkdirAll(cfg.VoicepacksStaticDir(), 0o755)

	feed := syncfeed.NewService(store)
	dist := distiller.New(store, feed, cfg.DeepSeek, nil)
	gate := mcpgate.New(store, cfg.MCPUpstreams, nil)

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	if err := gate.SeedDefaultCatalog(ctx); err != nil {
		log.Printf("seed mcp catalog: %v", err)
	}

	go runMaintenanceLoop(ctx, cfg, store, feed, dist, gate)

	api := httpapi.NewServer(cfg, store, cas, feed)
	srv := &http.Server{
		Addr:              cfg.Server.ListenAddr,
		Handler:           api.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		<-ctx.Done()
		shutCtx, shutCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer shutCancel()
		_ = srv.Shutdown(shutCtx)
	}()

	log.Printf("family-hub listening on %s (mdns=%s)", cfg.Server.ListenAddr, cfg.Server.MDNSService)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("listen: %v", err)
	}
}

// runMaintenanceLoop handles nightly distill, GC, cold HDD flush (using configured cron
// minute/hour with a >= daily latch so slow MCP calls never skip a run), and optional
// 15-minute single-disk write coalescing checkpoint.
func runMaintenanceLoop(ctx context.Context, cfg *config.Config, store *storage.Store, feed *syncfeed.Service, dist *distiller.Distiller, gate *mcpgate.Gate) {
	ticker := time.NewTicker(1 * time.Minute)
	defer ticker.Stop()

	distillH, distillM := parseCronHourMin(cfg.DeepSeek.DistillCron, 3, 15)
	flushH, flushM := parseCronHourMin(cfg.Storage.DailyColdFlushCron, 3, 30)

	var lastDistillDay, lastGCDay, lastFlushDay string
	var lastCoalesce time.Time

	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			day := now.Format("2006-01-02")
			curMins := now.Hour()*60 + now.Minute()

			if cfg.Storage.CoalesceWritesSingleDisk && time.Since(lastCoalesce) >= 15*time.Minute {
				_ = store.CheckpointAndVacuum(ctx)
				lastCoalesce = now
			}

			// Dispatch queued MCP jobs when upstreams are enabled.
			if _, err := gate.DispatchQueued(ctx); err != nil {
				_ = store.RecordError(ctx, "mcpgate", err.Error(), now.UnixMilli())
			}

			// Nightly DeepSeek 09s memory distillation (default 03:15).
			if curMins >= distillH*60+distillM && lastDistillDay != day {
				lastDistillDay = day
				sinceMs := now.Add(-24 * time.Hour).UnixMilli()
				nowMs := now.UnixMilli()
				_, _ = dist.ExpirePastCards(ctx, nowMs)
				if cfg.DeepSeek.APIKey != "" {
					for _, scope := range []string{"real:family", "real:husband", "real:wife"} {
						if _, _, _, err := dist.DistillScope(ctx, scope, sinceMs, nowMs); err != nil {
							_ = store.RecordError(ctx, "distiller", err.Error(), nowMs)
						}
					}
				}
			}

			// Billing fold + acked L0 14-day trim (03:25).
			if curMins >= 3*60+25 && lastGCDay != day {
				lastGCDay = day
				_, _ = store.FoldBillingOlderThan30Days(ctx, now)
				_, _ = feed.TrimAckedRawEvents(ctx, now.AddDate(0, 0, -14).UnixMilli())
			}

			// Cold HDD zstd flush + GFS snapshot pruning (default 03:30).
			if curMins >= flushH*60+flushM && lastFlushDay != day {
				lastFlushDay = day
				if _, err := store.ColdFlush(ctx, cfg.Storage.ColdHDDDir, now); err != nil {
					_ = store.RecordError(ctx, "cold_flush", err.Error(), now.UnixMilli())
				}
				_, _ = storage.PruneSnapshotsGFS(filepath.Join(cfg.Storage.ColdHDDDir, "snapshots"), now)
				_ = store.CheckpointAndVacuum(ctx)
			}
		}
	}
}

func parseCronHourMin(expr string, defHour, defMin int) (int, int) {
	var m, h int
	if n, err := fmt.Sscanf(expr, "%d %d", &m, &h); err == nil && n == 2 && h >= 0 && h < 24 && m >= 0 && m < 60 {
		return h, m
	}
	return defHour, defMin
}
