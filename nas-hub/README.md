# FamilyPocket NAS Hub (`nas-hub`)

Lightweight single-binary Go sync hub (`family-hub`, `< 50 MB` RAM) and BubbleTea SSH console (`familyctl`) for UGREEN NAS.

## Quick Deploy (UGREEN NAS Docker)

1. Copy the config template and set secrets via environment variables (never commit secrets):

```bash
cd nas-hub/deploy
cp config.example.yaml config.yaml
export HUSBAND_DEVICE_TOKEN="<random-32-byte-token>"
export WIFE_DEVICE_TOKEN="<random-32-byte-token>"
export DEEPSEEK_API_KEY="sk-..."
```

2. Start `family-hub` and `dsh-agent-host` (both capped at `10m × 3` JSON log files):

```bash
docker compose up -d --build
```

3. Verify health & diagnostics over SSH:

```bash
docker exec -it family-hub familyctl doctor
```

4. LAN Review UI (confirm baby face anchors & audition `.voicepack` files):
   Open `http://<NAS_LAN_IP>:8090/review`.

## Storage Notes
- Dual-pool NAS (SSD + HDD): keep `hot_ssd_dir` on M.2 SSD and `cold_hdd_dir` on HDD; cold `.sqlite.zst` snapshots flush once daily at `03:30` with GFS retention (`7d + 4w + 12m`).
- Single-HDD NAS: point both paths to the same directory and set `coalesce_writes_single_disk: true`.
