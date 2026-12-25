# FamilyPocket 架构与代码地图

> 详细工程契约、DDL、模型 ID 与温控/存储配额见 [`docs/design/family-assistant.md`](design/family-assistant.md)。

## 1. 仓库顶层目录

| 路径 | 职责 | 关键入口 |
|---|---|---|
| `app/` | Flutter iOS 主工程（无 NodeMobile/iSH，无 Android/OHOS/桌面宿主） | `app/lib/main.dart`、`app/ios/Runner/DshPlugin.swift` |
| `app/ios/Runner/Mlx/` | 原生 Swift MLX 推理与硬件调度核心 | `MlxChannel.swift`、`MlxSlotManager.swift`、`MlxLoopbackServer.swift`、`MlxAsrEngine.swift`、`MlxTtsEngine.swift`、`MlxFluxEngine.swift`、`RingAudioBuffer.swift`、`CoreMlEmbedFace.swift`、`IosNativeTools.swift` |
| `app/lib/mlx/` | Dart ↔ Swift `dsh/mlx` 通道与断点续传下载器 | `mlx_channel.dart`、`model_downloader.dart` |
| `app/lib/family_kb/` | 三分区本地 SQLite 知识库、回家同步器、DeepSeek 委派、1GB LRU 媒体缓存 | `family_kb_store.dart`、`family_sync_client.dart`、`deepseek_delegate.dart`、`media_lru_cache.dart` |
| `app/lib/mcp_outbox/` | Top-K 动态 MCP 路由与离线 `nas_queueable` 发件箱 | `mcp_outbox_router.dart` |
| `app/lib/network/` | Bonjour `_familyai._tcp` / 静态 LAN IP / 预留 Tailscale 解析 | `endpoint_resolver.dart` |
| `app/lib/tavern/` & `app/lib/speech/` | 酒馆本地 Gemma 4 + DeepSeek 辅助分流、情感标签 TTS 朗读 | `tavern_provider.dart`、`read_aloud.dart` |
| `app/lib/state/` & `app/lib/diagnostics/` | 精简模式、双机预设、2×5MB 脱敏环形日志 | `slim_mode_state.dart`、`family_presets.dart`、`ring_log_store.dart` |
| `nas-hub/` | 绿联 NAS 轻量 Go 服务与 BubbleTea SSH 控制台 | `cmd/family-hub/main.go`、`cmd/familyctl/main.go`、`internal/{storage,syncfeed,distiller,mcpgate,httpapi}`、`deploy/docker-compose.yml` |
| `bakery/` | Mac 离线重算力烘焙脚本 | `wechat_coldstart.py`、`encode_voicepack.py`、`prune_flux2_klein.py`、`extract_face_anchors.py` |
| `packages/` | 纯 Dart 共享包 | `dsh_client`（三分区记忆规则）、`dsh_tavern`（ST 引擎）、`dsh_remote`、`dartssh2` |
| `runtime/agent-host/` | NAS 侧轻量 Agent 宿主 | `bin/dsh-go-agents.js` |
| `tooling/ios/` | iOS 通道契约测试与无引擎 IPA 打包脚本 | `test-channel-contract.py`、`CHANNEL_COVERAGE.md`、`build-familypocket-ipa.sh` |

## 2. 核心数据与控制流

- **端侧推理与回环**：`dsh/mlx` 管理 `MlxSlotManager` 槽位与 `127.0.0.1` 回环服务，使 `CompanionMind`（`Qwen3.5-4B`）与 `dsh_tavern`（`Gemma 4 E4B` + 云端 `deepseek-flash` 辅助）零侵入直连本地模型。
- **温控与自愈**：`PerformanceChannel.swift` 四级温控迟滞状态机在 `.critical` 时直接触发 `MlxSlotManager.evictAll(reason: "thermal_critical")`，`CompanionMind.effectiveForThermal` 在 `.serious`/`.critical` 自动切云端 `deepseek-flash`。
- **端云双向同步**：手机写入单写者 `raw_events` 与离线 `mcp_outbox` → 回家连 Wi-Fi 经 `EndpointResolver` 访问 NAS `/family/v1/sync/{handshake,push,pull}` → NAS 凌晨 03:15 DeepSeek `09s` 蒸馏并 03:30 压缩归档至冷盘 → 手机拉取增量并裁剪满 14 天已确认 L0 与 `wal_checkpoint(TRUNCATE)`。
