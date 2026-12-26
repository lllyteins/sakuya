# AGENTS.md

FamilyPocket：面向 iOS（Swift MLX + Flutter）与绿联 NAS（Go）的家庭端云协同 AI 助手与酒馆多模态系统。
**单一事实源**：终版工程规范 [`docs/design/family-assistant.md`](docs/design/family-assistant.md) · 代码地图 [`docs/architecture.md`](docs/architecture.md)。

## 工程原则

1. **独立自洽优先（Standalone-First）**：任何手机端核心功能（模型拉取、本地三分区记忆读写与检索、端侧推理/朗读/生图）严禁强耦合依赖 NAS 在线；未配对 NAS 时零报错、零局域网弹窗，配对后通过单写者事件流无损追平。
2. **源码与测试为真源**：改动先看 `docs/architecture.md` 定位目标模块，保持最小改动与短直代码，不堆砌无意义抽象或过度防御。
3. **严守端侧内存与存储不变量**：
   - iOS 8 GB 内存互斥槽位（`Qwen3.5-4B` / `Gemma 4 E2B` / `FLUX.2 klein` 不叠加），不打入模型权重到 IPA（`< 45 MB`）。
   - 严禁记录/提交任何密钥、设备 Token、`DEEPSEEK_API_KEY`；诊断日志走 `RingLogStore`（`2×5MB` 入口脱敏）。
   - 禁手改生成物（`app/lib/l10n/gen/`、`brand_glyph.g.dart` 等）。
4. **新增 iOS 通道**：所有 `dsh/*` 通道须在 `app/ios/Runner/DshPlugin.swift` 注册并同步 `tooling/ios/CHANNEL_COVERAGE.md`，通过 `tooling/ios/test-channel-contract.py`。
5. **实事求是报告验证范围**：Linux 环境无 Xcode / 真机时，iOS 编译与真机指标明确标注「未运行」。

## 常用验证命令

| 改动面 | 命令 |
|---|---|
| NAS Go 服务 | `(cd nas-hub && go test ./...)` · `(cd nas-hub && go run ./cmd/familyctl doctor)` |
| Mac 烘焙脚本 | `python3 -m unittest discover -s bakery` |
| iOS 通道契约 | `python3 -B tooling/ios/test-channel-contract.py` |
| Flutter / Dart | `(cd app && DSH_TEST_FONT_DIR=/usr/share/fonts/opentype/noto flutter test test/family_kb/ test/tavern/tavern_mlx_routing_test.dart test/speech/ test/diagnostics/phase5_thermal_storage_test.dart test/modes/slim_mode_test.dart test/arch/)` |
| `dsh_client` | `(cd packages/dsh_client && dart test test/companion_memory_rules_test.dart)` |
| L10n 检查 | `python3 app/tool/l10n_merge.py --check` |
