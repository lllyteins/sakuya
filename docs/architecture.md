# FamilyPocket 架构与代码地图

> 详细工程契约、DDL、模型 ID 与温控/存储配额见 [`docs/design/family-assistant.md`](design/family-assistant.md)。

## 1. 仓库顶层目录

| 路径 | 职责 | 关键入口 |
|---|---|---|
| `app/` | Flutter iOS 主工程（无 NodeMobile/iSH，无 Android/OHOS/桌面宿主） | `app/lib/main.dart`、`app/ios/Runner/DshPlugin.swift` |
| `app/ios/GemmaRuntime/` | 本地 SwiftPM 包（`LiteRT-LM 0.21.0`），提供单份 `Gemma 4 E2B` 32,000 token 推理与双会话 KV 缓存 | `Package.swift`、`GemmaEngine.swift`、`SmallBatchEngine.swift`、`GemmaBench` |
| `app/ios/Runner/Mlx/` | 原生 Swift 推理槽位与回环网关核心 | `MlxChannel.swift`、`MlxSlotManager.swift`、`MlxLoopbackServer.swift`、`MlxAsrEngine.swift`、`MlxTtsEngine.swift`、`MlxFluxEngine.swift`、`RingAudioBuffer.swift`、`CoreMlEmbedFace.swift`、`IosNativeTools.swift` |
| `app/lib/mlx/` | Dart ↔ Swift `dsh/mlx` 通道、三级模型源解析（NAS → `hf-mirror` → `huggingface`）与断点续传校验下载器 | `mlx_channel.dart`、`model_registry.dart`、`model_downloader.dart`、`mlx_slot_arbiter.dart` |
| `app/lib/family_kb/` | 三分区本地 SQLite 写穿知识库、端侧蒸馏器、可选延迟接入 NAS 同步器、DeepSeek 委派、1GB LRU 媒体缓存 | `family_kb_store.dart`、`local_kb_distiller.dart`、`family_sync_client.dart`、`family_model_download.dart`、`deepseek_delegate.dart`、`media_lru_cache.dart` |
| `app/lib/mcp_outbox/` | Top-K 动态 MCP 路由与离线 `nas_queueable` 发件箱 | `mcp_outbox_router.dart` |
| `app/lib/network/` | Bonjour `_familyai._tcp`（仅显式开启）/ 静态 LAN IP / 预留 Tailscale 解析 | `endpoint_resolver.dart` |
| `app/lib/tavern/` & `app/lib/speech/` | 酒馆本地 Gemma 4 + DeepSeek 辅助分流、情感标签 TTS 朗读 | `tavern_provider.dart`、`read_aloud.dart` |
| `app/lib/state/` & `app/lib/diagnostics/` | 精简模式、双机预设、2×5MB 脱敏环形日志 | `slim_mode_state.dart`、`family_presets.dart`、`ring_log_store.dart` |
| `nas-hub/` | 绿联 NAS 可选延迟接入同步中枢（Go）与 BubbleTea SSH 控制台 | `cmd/family-hub/main.go`、`cmd/familyctl/main.go`、`internal/{storage,syncfeed,distiller,mcpgate,mdns,httpapi}`、`deploy/docker-compose.yml` |
| `bakery/` | Mac 可选离线预烘焙脚本（微信冷启动、音色预编码、FLUX 剪枝、人脸锚点） | `wechat_coldstart.py`、`encode_voicepack.py`、`prune_flux2_klein.py`、`extract_face_anchors.py`、`convert_kokoro_zh_mlx.py` |
| `packages/` | 纯 Dart 共享包 | `dsh_client`（三分区记忆规则）、`dsh_tavern`（ST 引擎）、`dsh_remote`、`dartssh2` |
| `runtime/agent-host/` | NAS 侧轻量 Agent 宿主与 `/mcp/:backend/invoke` 桥接 | `bin/dsh-go-agents.js`、`lib/agents/mcp-invoke.js` |
| `tooling/ios/` | iOS 通道契约测试与无引擎 IPA 打包脚本 | `test-channel-contract.py`、`CHANNEL_COVERAGE.md`、`build-familypocket-ipa.sh` |

## 2. 核心数据与控制流（v3.0 Standalone-First）

- **独立本地闭环（Standalone Local Loop，默认态）**：手机安装 IPA 即可零依赖运行——通过 `ModelSourceResolver` 按固定 revision 直连公开云镜像（`hf-mirror.com` / `huggingface.co`）按需拉取单文件 `Gemma 4 E2B`（`litert-community/gemma-4-E2B-it-litert-lm`）；家庭助手与酒馆共享同一份 `gemma4_e2b` 权重与 `MlxSlotManager` 单一执行租约（最多 2 份串行 KV 会话）；本地记录、`LocalKbDistiller` 与 `local_chat_turns` 写穿本地 SQLite（未配对 NAS 时零报错、零局域网探测）。
- **延迟接入 NAS 同步闭环（Late-Binding NAS Sync Loop，可选）**：未来随时配对绿联 NAS 后，`FamilySyncClient` 通过永久 `hub_id` 与逐事件 `sync_receipts` 核对并推送此前累积的 `raw_events`；NAS `syncfeed.Push` 在同一事务中物化增量并落盘回执，按 `(updated_at_ms, current_basis_seq)` 无损合并多设备状态。
- **温控、内存与自愈**：`PerformanceChannel.swift` 在 `.critical` 时触发 `MlxSlotManager.evictAll(reason: "thermal_critical")`；`MlxSlotManager` 基于 `os_proc_available_memory()` 与 `loading_guard` 实施安全水位和崩溃保护；温控、内存不足或模型未就绪绝不隐式切换云端。
