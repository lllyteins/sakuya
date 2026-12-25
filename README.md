# FamilyPocket

家庭端云协同 AI 助手 & 酒馆多模态系统（面向 iPhone 16 / 16 Pro + 绿联 NAS + Mac 离线烘焙工坊）。

完整工程规范与接口契约见 [`docs/design/family-assistant.md`](docs/design/family-assistant.md)，代码地图见 [`docs/architecture.md`](docs/architecture.md)。

## 核心特性

- **无本机 NodeMobile 引擎的轻量 iOS 客户端（`< 45 MB` IPA）**：彻底移除移动端 NodeMobile/iSH 包袱，模型权重统一由家里 NAS 按需拉取，不打入 IPA。
- **原生 Swift MLX 端侧多模态内核**：
  - `MlxSlotManager` 8 GB 统一内存互斥槽位调度（`Qwen3.5-4B` 日常助手 / `Gemma 4 E2B` 酒馆 / `FLUX.2 [klein] 4B` 本地生图）+ `loading_guard` 崩溃熔断 + 退后台 30 秒自动卸模。
  - `MlxLoopbackServer` 进程内 `127.0.0.1` OpenAI/Anthropic SSE 回环服务 + 静态前缀 `PromptCache` + 6-gram 复读截断。
  - `QuickCaptureIntent`（Action Button `<150ms` 纯内存环形缓冲抢先录音 + 夜间静默双震动）+ `Qwen3-ASR-0.6B` Token-ID Trie 动态热词偏置。
  - `Qwen3-TTS-12Hz-0.6B` 预编码 `.voicepack` 流式情感克隆朗读（`[emo:...|style:...]`、8 字首片即播、蓝牙断连毫秒静音）。
- **家庭三分区知识库 & 回家无感同步**：`real:family` / `real:husband` / `real:wife` 三命名空间，本地 SQLite `FTS5` + `<2ms` 拼音近音提示 + 手改纠错回流；外出直连 DeepSeek 联网委派并离线排队 `mcp_outbox`，回家连 Wi-Fi 通过 `/family/v1/*` 双向追平游标与 14 天 L0 裁剪。
- **绿联 NAS 低负载中枢（`< 50 MB` RAM）**：纯 Go 单二进制 `family-hub` + BubbleTea SSH 控制台 `familyctl` + `:8090` 嵌入式人脸/音色审核微页，每日 03:15 DeepSeek `09s` 蒸馏、03:30 冷刷盘 `.sqlite.zst`（GFS 7d/4w/12m）+ CAS 去重。
- **双机预设**：男主标准全功能模式（助手 + 酒馆 + 本地生图）；女主家人极简育儿模式（隐藏酒馆/科技/调试入口，跳过酒馆与生图权重）。
- **四级温控与零垃圾存储治理**：`PerformanceChannel` 迟滞温控联动 MLX 卸模与云端回退、`2×5MB` 脱敏环形日志、`1GB` 媒体 LRU 与 30 天缩略图降级。

## 仓库结构

```text
.
├── app/                   # Flutter iOS 主工程（无 Android/OHOS/桌面宿主）
│   ├── ios/Runner/Mlx/    # 原生 Swift MLX 槽位/回环/ASR/TTS/FLUX/CoreML/系统工具
│   └── lib/               # Dart UI、dsh/mlx 桥、family_kb、mcp_outbox、tavern、speech
├── nas-hub/               # 绿联 NAS Go 服务（family-hub + familyctl + Docker Compose）
├── bakery/                # Mac 离线烘焙脚本（微信冷启动、.voicepack、FLUX 剪枝、人脸锚点）
├── packages/              # 纯 Dart 共享包（dsh_client、dsh_tavern、dsh_remote、dartssh2）
├── runtime/agent-host/    # NAS 侧轻量 Agent 宿主（供 docker-compose 联动 agy/dsh）
├── tooling/ios/           # iOS 通道契约测试与无引擎 IPA 打包脚本
└── docs/                  # architecture.md 与终版规范 design/family-assistant.md
```

## 快速开始

### 1. 部署绿联 NAS 中枢
详见 [`nas-hub/README.md`](nas-hub/README.md)：
```bash
cd nas-hub/deploy
cp config.example.yaml config.yaml
# 设置 HUSBAND_DEVICE_TOKEN / WIFE_DEVICE_TOKEN / DEEPSEEK_API_KEY 环境变量
docker compose up -d --build
docker exec -it family-hub familyctl doctor
```

### 2. Mac 离线烘焙资源（可选）
```bash
python3 bakery/wechat_coldstart.py --input wechat.json --output coldstart.json --dry-run
python3 bakery/encode_voicepack.py --input-dir ./wavs --output-dir ./out --speaker-id mom --display-name 妈妈
python3 bakery/prune_flux2_klein.py --src ./FLUX.2-klein-4B --dst ./flux2-klein-4b-pruned-4bit
python3 bakery/extract_face_anchors.py --image baby_day20.jpg --person-id baby --display-name 宝宝 --age-stage-tag day_20 --output baby.json
```

### 3. 构建无引擎 iOS IPA（需 macOS + Xcode）
```bash
bash tooling/ios/build-familypocket-ipa.sh
```

### 4. 本地测试验证
```bash
(cd nas-hub && go test ./...)
python3 -m unittest discover -s bakery
python3 -B tooling/ios/test-channel-contract.py
(cd app && DSH_TEST_FONT_DIR=/usr/share/fonts/opentype/noto flutter test test/family_kb/ test/tavern/tavern_mlx_routing_test.dart test/speech/read_aloud_emotion_test.dart test/diagnostics/phase5_thermal_storage_test.dart test/modes/slim_mode_test.dart test/arch/)
```

## 开源协议与致谢

本项目基于开源项目 [ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go) 进行家庭私有化深度定制，遵循 **AGPL-3.0** 协议（见 [`LICENSE`](LICENSE) 与 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)），仅供家庭内部自签使用。
