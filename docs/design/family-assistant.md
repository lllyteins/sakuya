# 家庭端云协同 AI 助手 & 酒馆多模态系统 — 终版可执行工程规范（v3.0 Standalone-First Master Spec）

> [!IMPORTANT]
> **给执行本方案的 Remote AGY Session 的顶层指令**：
> 本文档是经用户最终拍板的**完整可执行工程蓝图（Single Source of Truth）**。技术路线已锁定为 **路线 B：基于开源 [ccch1mneyyy/dsh-go](https://github.com/ccch1mneyyy/dsh-go) 进行家庭私有化深度定制与机智优化**（剥离移动端臃肿的 NodeMobile 本机引擎，注入原生 Swift `mlx-swift` / `mlx-audio-swift` 多模型推理内核，并在绿联 NAS 部署超低负载家庭知识与 MCP 中枢）。请严格按照本文档的目录边界、模型 ID、接口契约、SQLite DDL、温控/存储红线及第 9 节 Phase 0–5 顺序推进实现与验证。

---

## 1. 项目背景、硬件基线与设计边界

### 1.1 家庭成员与硬件环境
* **男主（开发者）**：**iPhone 16**（A18 芯片，8GB 统一内存，约 60 GB/s 内存带宽）；AI 工程师，高频浏览 X (Twitter)、知乎、小红书科技资讯；同时需要**高效日常个人助手**与**高表现力酒馆（SillyTavern 角色扮演）**。
* **女主（家人）**：**iPhone 16 Pro**（A18 Pro 芯片，8GB 统一内存，120Hz ProMotion 屏幕）；默认启用**精简模式（Simple Mode）**，隐藏酒馆、科技资讯与硬核调试入口，专注家庭日常问答、育儿记录与相册检索，要求零维护、零闪退、零发热困扰。
* **新生小宝宝**：刚出生 20+ 天，面部特征每两周快速变化，夜间喂奶/换尿布等场景需支持**单手盲操与静默震动反馈（不外放吵醒宝宝）**。
* **家里绿联 NAS（UGREEN NAS）**：轻量级 x86 Docker 环境（算力与内存一般，无独立显卡；大概率含 SSD + HDD 机械盘，配置需同时兼容纯 HDD 聚合刷盘）。目前已运行容器：
  * `agy`：接入 Gemini（Token Plan），主力负责写代码与重度工程任务；
  * `deepseek-harness`（DSH）：接入 DeepSeek API，主力负责高频、低成本日常 Agent 任务；
  * `botmux`：连接飞书，供夫妻日常问答与制作宝宝表情包；
  * 自研「宝宝相册 & 健康记录 App」：**一期暂不直接耦合代码**，预留通过 **MCP（Model Context Protocol）** 在二期无感接入。
* **家里电脑（Mac Apple Silicon）**：用于 ① `ssh` 登录绿联 NAS 操作 **`familyctl` 终端控制台**；② 运行离线重算力烘焙脚本（`family-bakery`：微信 4.x 历史记录本地解密、TTS 音色参考音频预编码 `.voicepack`、`FLUX.2 [klein] 4B` 文本编码器剪枝瘦身、初始家庭人脸锚点提取）。

### 1.2 已锁定的架构边界（Do & Don't — v3.0 Standalone-First）
0. **手机端完全独立自洽准则（Rule 0 — Standalone-First Autonomy）**：iOS IPA（`< 45 MB`）安装后**严禁对绿联 NAS 或 Mac `bakery` 存在任何运行时/安装/模型下载强耦合**。未配对 NAS 时处于默认健康的独立运行态：零报错横幅、零未经触发的 iOS 局域网 Bonjour 弹窗；开源 MLX 模型直接经三级源解析（已配对 NAS → `hf-mirror.com` → `huggingface.co`）按需拉取；本地 SQLite 三分区记忆卡、热词与端侧蒸馏（`LocalKbDistiller`）即时写穿可用；家庭 NAS 作为**可选的延迟接入（Late-Binding）多端同步、冷归档与重型 MCP 中枢**，未来随时配对后通过单写者事件流无损合并历史。
1. **网络连通**：一期**不依赖 Tailscale**。未配对 NAS 时零局域网探测；配置 NAS 后支持「手机本地离线模型 + 4G/5G 直连公网 `api.deepseek.com`」与回家 Wi-Fi（显式开启 Bonjour/mDNS 或静态 IP）自动同步回放。所有 NAS 请求统一经过 `EndpointResolver`，预留 Tailscale 地址实现零代码升级。
2. **视觉生成边界**：**只做手机端本地生图（`FLUX.2 [klein] 4B`），不做生视频**。生图既可从日常助手跳转完成小任务，也可在酒馆对话内直接触发生成角色/场景插画。
3. **合规、付费签名与私有自用**：`dsh-go` 核心为 AGPL-3.0 协议，衍生构建仅供家庭内部自签/TestFlight 使用；**必须使用 \$99/年 付费 Apple Developer Program 账号签名**（免费 Apple ID 个人签名无法开启 `increased-memory-limit`、`AlarmKit` 与跨 Widget 的 `App Groups`，会导致 8 GB 机型被系统锁死在 ~3 GB 内存上限而必然 Jetsam 崩溃）；按规范替换自有应用名、Bundle ID、App Group 与图标，不保留原项目品牌标识与吉祥物素材，并彻底关闭匿名统计上报。

---

## 2. 全栈模型选型总表（含三级下载源与精确公开仓库 ID）

所有端侧模型**严禁打入 iOS IPA 安装包**（保持 IPA 净体积 `< 45 MB`）。模型拉取统一由 **`ModelSourceResolver` 三级源** 驱动（`auto`: 已配对 NAS 3s 探测 → `https://hf-mirror.com` → `https://huggingface.co`，支持切换 `hfMirror` / `huggingFace` / `nasOnly`），独立模式无需 NAS 即可直接从公开云镜像断点续传校验下载；若配置了绿联 NAS，大模型可缓存在 `/family_ai/models/` 提供局域网千兆加速，轻量 `.voicepack` 存放在 SSD 热区以保机械盘休眠（老婆手机跳过酒馆与生图，搭配 `Kokoro-82M` 约占 ~3.7 GB，若启用 `Qwen3-TTS` 约占 ~5.3 GB）。

### 2.1 移动端本地与云端模型矩阵（实测 Hugging Face 权重体积与 8 GB 内存红线）

> **8 GB 内存并发铁律**：iPhone 16 / 16 Pro 开启 `increased-memory-limit` 后可用上限约 ~4.8–5.2 GB。**严禁同时驻留 4B LLM + ASR + Qwen3-TTS**；语音对话模式采用分时互斥（ASR 转写完毕释放后再跑 LLM，或日常朗读优先用 ~150 MB `Kokoro-82M` / 系统 `.premium` 语音），酒馆 8 GB 机型默认使用 `gemma-4-e2b-it-4bit`（实测权重 3.55 GB / 3.31 GiB）。

| 模块角色 | 首选模型名称 | 精确权重 ID (Hugging Face 公开仓库) | 量化与推理运行时 | 实测权重 / 活跃内存 | 核心职责与选型依据 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **日常助手主脑** | **`Qwen3.5-4B`** *(语音低内存备选: `Qwen3.5-2B`)* | `mlx-community/Qwen3.5-4B-4bit` | MLX 4-bit (`mlx-swift-lm`) | **~2.89 GB** *(2B 约 1.4 GB)* | 默认 Non-Thinking 秒回；中文口语最地道无翻译腔；`3:1` Gated DeltaNet 混合线性注意力省 70%+ KV Cache；原生支持图文理解与并行 Tool Calling |
| **酒馆 RP 主脑** | **`Gemma 4 E2B`** | `mlx-community/gemma-4-e2b-it-4bit` *(Phase 6 可选 QAT 纯文本烘焙 `google/gemma-4-E2B-it-qat-mobile-transformers` 磁盘直降至 ~2.60 GB)* | MLX 4-bit (`MLXLLM` / `mlx-swift-lm`) | **磁盘 3.55 GB / 活跃 ~2.60 GB** *(自动剥离 611 MB `audio_tower` + 335 MB `vision_tower`，保留 1.03 GB 35 层解码器 + 226 MB 词表 + 1.34 GB `mmap` PLE)* | 小说级细腻文笔、心理与氛围渲染极强，无机械说教感；进入酒馆时由槽位管理器自动卸载 Qwen 切入 |
| **语音检测 (VAD)** | **`Silero VAD v5`** | `snakers4/silero-vad` (CoreML/ONNX) | CPU 推理 | **~10 MB** | 按键 0.15s 瞬时启动人声切分与静音判停 (`1.0s`)，防静音段触发 ASR 幻觉 |
| **上下文语音识别 (ASR)** | **`Qwen3-ASR-0.6B`** | `mlx-community/Qwen3-ASR-0.6B-4bit` *(或 `6bit`)* | MLX 4/6-bit (`mlx-audio-swift`) | **~675 MB** | LLM-Decoder 架构，原生支持 System Prompt 上下文注入 + 解码期 Token-ID Trie 动态热词偏置；覆盖普通话、中英混说及 22 种中文方言 |
| **本地情感克隆 TTS (酒馆主力)** | **`Qwen3-TTS-12Hz-0.6B`** | 克隆版: `mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit`（支持 `.voicepack` 克隆，**无 `style` 自然语言分支**）；指令版: `Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice`（9 个内置说话人支持 `style:`） | MLX 5-bit (`mlx-audio-swift` / `MLXAudioTTS`) | **权重 1.69 GB** *(仅挂解码器 ~1.2 GB，分时互斥)* | 3~5 秒零样本音色克隆靠切换 5 个预编码情绪 `.safetensors` 控制情绪；12Hz 多码本流式解码首包 `<100ms`，输出 `24kHz` 单声道 PCM |
| **本地超轻 TTS (日常主力)** | **`Kokoro-82M`** | `mlx-community/Kokoro-82M-bf16` *(公开云直拉，自动过滤 `samples/` 与 `.pt`；可选 Mac `bakery/convert_kokoro_zh_mlx.py` 预烘焙中文 v1.1 版至 NAS)* | MLX (`mlx-audio-swift`) | **~150 MB** | 仅 82M 参数（StyleTTS2 架构），日常问答低功耗高自然度朗读（生成速度 >10× 实时），可与 4B 主脑安全共存 |
| **零功耗温控兜底 TTS** | **iOS 原生增强语音** | `AVSpeechSynthesizer` (筛选 `.premium`/`.enhanced`) | iOS 系统守护进程 | **0 MB** | 系统进程托管，0 App 内存与 0 GPU 发热；当机身温控 `>= .serious` 或夜间极简确认时自动无感接管 |
| **本地图像生成** | **`FLUX.2 [klein] 4B`** | `mlx-community/FLUX.2-klein-4B-4bit` *(iPhone `MlxFluxEngine.swift` 加载时自动跳过 `layers.28..35` 与 `lm_head` 实现 ~1.5 GB 编码器，无需 Mac 预剪枝；`bakery/prune_flux2_klein.py` 保留为 NAS 可选预烘焙)* | MLX `int4` (`flux-2-swift-mlx` 改造) | **峰值 ≤ 2.9 GB** *(三段串行)* | Apache 2.0；4 步蒸馏直出高清图并支持参考图编辑；助手与酒馆共用，运行时暂卸聊天主脑确保绝不 OOM |
| **端侧语义向量** | **`bge-small-zh-v1.5`** *(或 `Qwen3-Embedding-0.6B`)* | `BAAI/bge-small-zh-v1.5` (CoreML FP16) | CoreML ANE | **~48 MB** | 走 ANE 不占 GPU，专供本地 SQLite `sqlite-vec` 语义检索与 MCP 工具 Top-K 动态路由匹配 |
| **端侧人脸识别** | **Apple `Vision` + `ArcFace`** | `VNDetectFaceRectangles` + `w600k_mbf.onnx` (MobileFaceNet CoreML) | CoreML ANE | **~12 MB** | 5ms 内本地提取 512 维人脸向量比对 `<50KB` 的 `face_anchors.bin`，认出爸妈与小宝宝后注入 VLM 上下文 |
| **云端委派与联网模型** | **DeepSeek API** | `deepseek-flash` / `deepseek-reasoner` (`https://api.deepseek.com/anthropic`) | HTTPS SSE 直连 | **0 MB** | 复杂推理委派、内置联网检索 (`deepseek_web_search` / `deepseek_read_url`)、酒馆后台异步总结辅助模型、以及本地/NAS 家庭记忆蒸馏 |

### 2.2 本地情感克隆 TTS（`Qwen3-TTS-12Hz-0.6B`）深度定制与防爆内存规范
1. **能力边界澄清（Base 克隆 vs CustomVoice 指令）**：`Qwen3-TTS-12Hz-0.6B-Base` 支持 3~5 秒零样本克隆但**架构上不含自然语言 `instruct/style` 分支**；因此自定义克隆音色（`.voicepack`）完全通过 `[emo:<tag>]` 切换 5 个预编码情绪锚点 `.safetensors` 控制情绪，仅当选用内置 `CustomVoice` 说话人时才透传 `style:` 指令。
2. **核心防 OOM 铁律 —— 预编码多情绪 `.voicepack` 特征包**：
   * 在 8GB iPhone 上，若一边驻留 4B 主脑一边调用 `Qwen3-TTS` 参考音频编码器实时编码 `.wav`，瞬时计算图尖峰会触发 Jetsam 闪退。
   * **标准流程**：每个角色卡准备 **5 段各 3.5 ~ 4.5 秒（严禁 >5 秒）**、24kHz 单声道无伴奏干音：`neutral`、`gentle_whisper`、`cheerful`、`teasing`、`emotional`。在 Mac 的 `bakery/encode_voicepack.py` 上预编码打包为 `.voicepack` 同步至 NAS SSD 热区与手机。手机运行时**跳过音频编码器**，直接加载 `.voicepack` 条件张量流式解码。
   * **手机端低频现场录音保护流程**：点击现场录 4 秒造音色时，`MlxSlotManager` **先卸载当前主脑并 `MLX.Memory.clearCache()`** → 编码落盘 `.voicepack` → 恢复主脑。
3. **酒馆与有声助手动态情绪路由**：
   * 在角色 Prompt 中约定段首输出隐藏情绪头 `[emo:teasing]`（或 `CustomVoice` 模式 `[emo:teasing | style:语速稍快，尾音轻笑]`），UI 渲染与历史文本必须调用 `stripEmotionDirective()` 自动剥离该标签。
   * 复用并增强 `app/lib/speech/read_aloud.dart`：先经 `parseEmotionDirective()` 与 `speakable()` 清洗，**首片满 8 个汉字且遇分句标点（`，。！？…`）立即送入 `MlxChannel.speakTtsChunk` 流式合成**（不可用 `ttsLoaded` 作为首次调用门控，须传 `voicepackPath`），后续按 100~150 字分片。

---

## 3. 基于 `dsh-go`（路线 B）的精准裁剪与 8 项机智架构优化

我们**不是生硬套壳**，而是在 `dsh-go` 现有精密架构上做**减法瘦身**与**原生 MLX 赋能**。

### 3.1 `dsh-go` 瘦身裁剪清单（去掉所有非家庭核心包袱）
1. **彻底剥离移动端 NodeMobile 与 iSH Linux 本机引擎（立省 160MB+ 包体积与常驻内存）**：
   * 构建 iOS 时**不执行** `tooling/ios/prepare-engine.sh` 和 `build-ish.sh`（不嵌入 `DshNodeHost.framework`、`DshGuest.framework`）。`app/ios/Runner/DshPlugin.swift` 已有 `EngineChannel.isBundled == false` 时的 `SilentEvents("dsh/runtime/events")` 优雅降级。
   * 引导页（`app/lib/ui/shell/root_gate.dart`）移除“解压安装本机引擎”步骤，首次启动**直接进入独立就绪态（Standalone Ready）**，无需配对 NAS 即可直接配置 DeepSeek API Key 或从公开云镜像下载端侧模型并开始使用；家庭 NAS 同步在设置页作为可选增强项随时接入。
2. **默认冻结并隐藏泛社交与游戏化模块**：
   * 在 `app/lib/state/slim_mode_state.dart` 中将 **门廊盲信箱社交（`porch`）、3D 鲸屿盒庭（`whale_island`）、社区论坛（`forum`）、创意工坊（`workshop`）、悬浮桌宠 PiP（`pets`）** 默认硬关闭，不初始化其后台轮询与 Cloudflare `share-worker` 请求；关闭 `usage_stats.dart` 外部遥测上报。
   * **女主手机预设**：在设置中提供一键切换「家人极简视图」，进一步隐藏酒馆、科技资讯分区、模型参数调试与生图工坊，首页仅呈现清爽对话流、家庭知识速查卡片与输入框上方的 `dock_stack` 任务提示条。
3. **新增必备 iOS Entitlements 与 `Info.plist` 权限声明（严格分离）**：
   * **`app/ios/Runner/Runner.entitlements`**（需付费 Apple Developer 账号）：`<key>com.apple.developer.kernel.increased-memory-limit</key><true/>`、`<key>com.apple.developer.kernel.extended-virtual-addressing</key><true/>`（解锁 iPhone 16 / 16 Pro ~4.8GB 可用内存上限）、`com.apple.developer.alarmkit`、`com.apple.developer.networking.multicast` 与 `com.apple.security.application-groups`；
   * **`app/ios/Runner/Info.plist`**（严禁写入 `.entitlements` 否则签名失败）：`NSAlarmKitUsageDescription`、`NSCalendarsFullAccessUsageDescription`、`NSRemindersFullAccessUsageDescription`、`NSLocalNetworkUsageDescription` 与 `NSBonjourServices` 声明 `_familyai._tcp`。

### 3.2 超越原版 `dsh-go` 的 8 项机智架构优化

#### 优化 1：进程内 `127.0.0.1` 回环协议网关 —— 零侵入让 `dsh_tavern` 与 `companion_light` 原生跑上 MLX！
* **巧思**：原版 `dsh-go` 的 `packages/dsh_tavern`（`TavernModelClient`）和 `companion_light.dart`（`CompanionMind`）全部基于标准的 HTTP SSE（OpenAI Chat Completions 与 Anthropic Messages 协议）设计，且原生支持“无需 API Key 的本地自定义地址”。
* **做法**：在 Swift 原生层编写 `MlxLoopbackServer.swift`（绑定 `127.0.0.1:<随机空闲端口>` 并注入随机进程级 Bearer Token 防本机其他 App 蹭调），对外同时暴露 `/v1/chat/completions` 与 `/anthropic/v1/messages` 流式端点，底层直接驱动 `MlxSlotManager` 中的 `Qwen3.5-4B` 或 `Gemma 4 E2B`！
* **收益**：**一行代码都不用魔改 `packages/dsh_tavern` 复杂的世界书、宏、正则、MVU 状态机和消息树核心逻辑**，酒馆只需默认选中内置的 `On-Device Gemma 4` 渠道即可丝滑流式运行！

#### 优化 2：酒馆「端侧主模型 + 云端异步辅助模型」拆解 —— 彻底消灭酒馆连聊过热！
* **痛点**：酒馆开启 Agent 增强层（导演提示、状态栏变量结算、前情提要压缩）后，如果主回复和后台回合后整理全在手机 GPU 上跑，每轮等于连续跑两次大模型，手机必热。
* **巧思**：直接利用 `app/lib/tavern/tavern_provider.dart` 现成设计好的 **`auxiliary`（辅助模型，默认 `thinking: false`）双通道机制**！主通道（`activeChannel`）指向本地 `127.0.0.1` 的 **`Gemma 4 E2B`** 负责即时文学对白（保护隐私与文风）；`auxiliary` 辅助通道按三级阶梯自动路由：
  1. **有网在线**：自动指向云端超便宜的 **`deepseek-flash`**（`0 MB` 本机内存、`0` 本机 GPU 发热）；
  2. **无网离线（当前 MVP）**：`auxiliary = null`，回合后整理推迟到累计 10 轮或连 Wi-Fi 后批处理；
  3. **无网离线（Phase 6 热插拔升级 · iOS 26+）**：将 `auxiliary` 路由至 `MlxLoopbackServer` 虚拟模型 `"apple-ane-aux"`，底层调用 Apple `FoundationModels`（`SystemLanguageModel.default` 原生运行于 **Apple Neural Engine**，约 1/13 GPU 能耗且 **0 MB** App Jetsam 占用，绝不驱逐 GPU 上的 `Gemma 4 E2B`）。

#### 优化 3：Action Button `<150ms` 原生环形缓冲抢先录音（`Record-While-Loading`）
* **改造 `app/ios/Runner/SiriIntents.swift` 与 `VoiceChannel.swift`**：原版 `VoiceInputIntent` 只跳转打开输入框不自动开麦。我们新增专属 `QuickCaptureIntent`（iOS 18+ 遵循 `AudioRecordingIntent` 协议，实现锁屏免解锁绑定 iPhone 16 侧边 Action Button 与锁屏 `ControlWidget`）：
  * 按下瞬间（`t = 0.15s`），不等 Flutter 页面渲染完、更不等 3GB 模型加载，Swift 原生层**立刻触发轻震动（夜间静音时段用双轻震代替提示音）并启动 `AVAudioEngine`（经 `AVAudioConverter` 重采样为 `16kHz` 单声道 PCM）写入内存 `60 秒环形缓冲区（RingBuffer）`**；
  * 后台先异步加载 `Qwen3-ASR-0.6B`（`~0.4s` 就绪后立刻从 RingBuffer 头部追赶流式转写，零丢字）；转写完成并释放 ASR 槽位后再加载 `Qwen3.5-4B`（`~1.3s` 就绪后趁用户还在说话，提前把固定的 `[System Prompt + 1200字家庭记忆块]` 做完 **`PromptCache` 预热 Prefill**），严禁 ASR 与 4B 主脑同时驻留；
  * 用户第 3 秒说完松口时，`Qwen3.5-4B` 只需算最后二十个字，`0.3s` 内即刻响应！

#### 优化 4：三层“刚出现即生效 + 越用越准”上下文 ASR 管线
在 `MlxAsrEngine.swift`（驱动 `Qwen3-ASR-0.6B`）中建立三级生僻词召回网：
1. **第 1 层（0 延迟即时生效）**：从当前会话最近 3 轮消息、刚通过 Share Extension 分享进来的文章标题、以及当前激活的记忆卡 `keywords` 中实时抽取专有名词，一方面拼入 `Qwen3-ASR-0.6B` 的 System Context Prompt，另一方面实时编译进内存 **Token-ID Trie（Aho-Corasick 前缀树）**，在自回归解码每一步对匹配前缀的子词施加 `+2.0` Logit 动态奖励——**屏幕上上一秒刚出现的人名/药名/AI 术语，下一秒开口 100% 认准**。
2. **第 2 层（`<2ms` 拼音近音兜底提示）**：转写结果出炉后，用本地轻量汉字转拼音表计算与 `family_lexicon` 词条的拼音编辑距离；若发现距离 `≤ 1` 的高度疑似同音词（如把 `botmux` 识成 `波特姆斯`、把 `伊可新` 识成 `一棵心`），不强行篡改原文，而是在喂给 `Qwen3.5-4B` 时附带隐藏系统注记 `[ASR近音候选: "一棵心" 可能指家庭词条 "伊可新"]`，由主脑结合上下文精准理解。
3. **第 3 层（手改一次、全家终身记住）**：用户在输入框修改了刚转写出的错别字并发送时，自动捕获 `{wrong_pinyin -> correct_term, weight_boost}` 写入本地 `lexicon_entries`，回家连 Wi-Fi 同步至绿联 NAS 合并后分发给夫妻双端。

#### 优化 5：`FLUX.2 [klein] 4B` 剪枝瘦身 + 三段串行驻留 + Tiled VAE
* 在 Mac `family-bakery` 预处理阶段，将 `FLUX.2 [klein] 4B` 所用的 36 层 `Qwen3-4B` 文本编码器**直接剪去第 28~36 层及 `lm_head`**（因 FLUX.2 仅提取第 `9, 18, 27` 三层拼接为 `2560 × 3 = 7680` 维特征，剪枝后编码器从 ~2.3GB 降至 **~1.5GB**，精度 100% 零损）。
* 触发 `HEADER-V1`（`〔生成图像 · 1:1 · 1 张 · FLUX.2-klein〕`）或酒馆内嵌画图指令时，`MlxSlotManager` 执行严格串行流水线：
  1) 保存当前聊天 `PromptCache` 元数据并卸载聊天 LLM → `MLX.Memory.clearCache()`；
  2) 加载 `1.5GB` 剪枝版文本编码器算完 Prompt Embedding（几 MB）→ 立即销毁并清缓存；
  3) 设置 `MLX.Memory.cacheLimit = 32 * 1024 * 1024`，加载 `2.3GB` 4-bit DiT 跑完 **4 步去噪**（每步间隙检查原子 `isGpuExecutionAllowed` 与 `scenePhase == .active`，在 `willResignActive` 即刻中断并同步 `MLX.Stream.synchronize()` 排空防 Metal 后台崩溃）→ 立即销毁 DiT 并清缓存；
  4) 加载 VAE 执行 **`512×512` Tiled 分块解码**输出原图 → 恢复聊天主脑。全程峰值内存死锁在 `< 2.9 GB`。

#### 优化 6：升级 `09s` 证据锚定记忆库支持家庭三分区（`family` / `husband` / `wife`）+ 新生儿滑动人脸锚点
* 继承 `packages/dsh_client/lib/src/companion_memory_rules.dart` 严苛的**逐字 `quote` 原话证据校验、乐观锁 `row_rev`、防剧本台词污染守卫与 `1200 字` 召回上限**，把原本单一的 `scope: 'real'` 扩展为支持家庭多命名空间：`real:family`（夫妻共享育儿/家庭事务）、`real:husband`（你的 X/知乎/小红书 AI 资讯与代码灵感）、`real:wife`（老婆个人备忘）。
* 拍照或选图提问时：先过原生 iOS `Vision` + `5MB` CoreML ArcFace 比对 `<50KB` 的 `face_anchors.bin`（宝宝拥有按每 14 天滚动追加的多阶段特征向量池），在 `5ms` 内生成确定性视觉身份标签 `[图中人物: 妈妈, 宝宝(第24天)]`，再连同压缩图交给 `Qwen3.5-4B` 原生视觉塔理解动作与场景。

#### 优化 7：智能分级委派（本地 `Qwen3.5-4B` ⇄ 云端 `DeepSeek` 原生联网 ⇄ 离线可排队 `NAS MCP`）
* 给日常助手 `Qwen3.5-4B` 固定装配精简高命中工具集：
  * **本机秒执行工具**：`memory_search`（查 `FTS5 + sqlite-vec` 随身库）、`memory_record`（记闪念/喂奶/车位）、`ios_alarm`（调 `AlarmKit` 穿透静音真闹钟）、`ios_schedule`（调 `EventKit` 日程/提醒事项）、`ios_shortcut`（调系统快捷指令）、`generate_image`（跳本地 `FLUX.2 klein`）。
  * **公网云端委派工具（复用改造 `companion_light.dart` 的 Anthropic Wire）**：
    * `ask_deepseek_online(query, need_deep_think)`：当涉及实时科技动态、医学育儿指南查证或超纲难题时，直接请求 `https://api.deepseek.com/anthropic`，按需挂载服务端内置的 **`deepseek_web_search`** 与 **`deepseek_read_url`**（分享 X/知乎链接直接抓全文总结！），拿到结果后剥离云端 `thinking` 块，交回本地记录并口语化播报。
  * **动态 Top-K 注入的可离线排队 NAS MCP 工具（`nas_queueable`）**：
    * 手机本地缓存从绿联 NAS 同步来的 `mcp_tools_catalog`（一期挂载 `agy_coding_task`，二期零改代码挂载 `baby_album_record` / `baby_album_query`）。每轮根据用户语句通过本地 `bge-small-zh` `<3ms` 仅挑出 **Top 3** 最相关 MCP Schema 注入模型；若当前不在家（未连 NAS Wi-Fi），`nas_queueable` 类工具调用自动存入本地 `mcp_outbox` 表并在输入框上方 `dock_stack` 显示 `待回家同步执行 (1)`，进家门连上 Wi-Fi 自动回放！

#### 优化 8：单写者无锁追加流（Append-Only Feed）双向同步 + 绿联 NAS 复用 `dsh-go` `agent-host`
* 借鉴 `dsh-go` 蜂巢（`docs/design/agent-hive.md`）的单写者流哲学：老公手机（`dev_husband`）、老婆手机（`dev_wife`）、绿联 NAS（`hub_nas`）各自只往自己的 `event_log` 追加带单调序号 `seq` 的事件，回家连 Wi-Fi 后仅交换 `{last_acked_seq}` 即可毫秒级无锁互相同步，彻底消灭双端并发改库锁死问题。
* 绿联 NAS 上直接并行运行 `dsh-go` 仓库内现成的轻量 **`runtime/agent-host`（`dsh-go-agents serve`）**，零重复造轮子即可把你 NAS 现有的 `deepseek-harness` 与 `agy` 容器统一纳入蜂巢会话与 `asks` 集中审批卡片！

---

## 4. 代码工程结构与精确改造地图（供 AGY 导航）

新仓库基于 `dsh-go` Fork 初始化，同时在顶层新增 `nas-hub/`（绿联 NAS 极轻 Go 服务与 SSH 控制台）和 `bakery/`（家里 Mac 离线算力工坊）：

```text
family-assistant/                  # Fork 自 ccch1mneyyy/dsh-go 并私有化改造
├── app/                           # Flutter 跨端主工程 (iOS 重点定制，不打包 NodeMobile)
│   ├── ios/
│   │   ├── Runner/
│   │   │   ├── Runner.entitlements          # [改] 新增 increased-memory-limit、AlarmKit、AppGroup
│   │   │   ├── DshPlugin.swift              # [改] 注册新增的 MlxChannel、IosNativeToolsChannel
│   │   │   ├── SiriIntents.swift            # [改] 新增 QuickCaptureIntent (Action Button 0.15s 抢先录音)
│   │   │   ├── PerformanceChannel.swift     # [改] 扩展四级温控事件联动 MLX 推理/TTS 自动降级
│   │   │   └── Mlx/                         # [新增目录] 原生 Swift MLX 推理与硬件调度核心
│   │   │       ├── MlxSlotManager.swift     # 8GB 内存互斥槽位状态机 + loading_guard 崩溃熔断器
│   │   │       ├── MlxLoopbackServer.swift  # 127.0.0.1 OpenAI/Anthropic SSE 兼容回环服务 (含 PromptCache)
│   │   │       ├── MlxAsrEngine.swift       # Silero VAD + Qwen3-ASR-0.6B + Token-ID Trie 实时热词偏置
│   │   │       ├── MlxTtsEngine.swift       # Qwen3-TTS-12Hz-0.6B (.voicepack 预编码特征流式解码 + 现场录音编包)
│   │   │       ├── MlxFluxEngine.swift      # FLUX.2 [klein] 4B 三段串行加载 + Tiled VAE + 后台挂起保护
│   │   │       ├── CoreMlEmbedFace.swift    # bge-small-zh 向量提取 + Vision/ArcFace 动态人脸锚点比对
│   │   │       ├── RingAudioBuffer.swift    # 60s 16kHz PCM 纯内存环形缓冲 + 来电/拔耳机中断保护
│   │   │       └── IosNativeTools.swift     # AlarmKit 真闹钟 + EventKit 日历提醒 + Shortcuts 桥接
│   │   └── QuickCaptureControl/             # [新增 Extension] 锁屏与控制中心一键开麦 ControlWidget
│   └── lib/
│       ├── mlx/                             # [新增目录] Dart <-> Swift dsh/mlx 通道封装、模型按需下载器
│       ├── family_kb/                       # [新增目录] 三分区知识库、SQLite FTS5/vec 检索、拼音近音提示、回家同步器
│       ├── mcp_outbox/                      # [新增目录] Top-K 动态 MCP 注入器与离线可排队回放器
│       ├── network/endpoint_resolver.dart   # [新增] Bonjour(_familyai._tcp) + 静态 IP + 预留 Tailscale 解析器
│       ├── companion/companion_mind.dart    # [改] 新增内置 On-Device Qwen3.5-4B 渠道与温控自动切 DeepSeek 逻辑
│       ├── tavern/tavern_provider.dart      # [改] 默认主模型绑定本地 Gemma 4 E2B，辅助模型绑定云端 deepseek-flash
│       ├── speech/read_aloud.dart           # [改] 解析 [emo:...|style:...] 路由至本地 MlxTtsEngine / 温控降级系统 TTS
│       └── state/slim_mode_state.dart       # [改] 默认剥离鲸屿/门廊/论坛/桌宠，新增「家人极简模式」预设
├── packages/
│   ├── dsh_client/                          # [改] companion_memory_rules.dart 扩展 real:family / husband / wife 分区
│   └── dsh_tavern/                          # [保留直接复用] 纯 Dart ST 引擎 (V3卡/世界书/正则/分支树/MVU)
├── nas-hub/                       # [新增顶层目录] 部署在绿联 NAS 上的超低负载 Go 单二进制 (< 50MB RAM)
│   ├── cmd/family-hub/main.go               # HTTP/WS 同步网关 + 夜间 DeepSeek 记忆蒸馏器 + 静态模型/.voicepack 分发 + :8090 审核微页
│   ├── cmd/familyctl/main.go                # BubbleTea SSH 交互式终端控制台 (kb / lexicon / voice / mcp / doctor)
│   ├── internal/
│   │   ├── syncfeed/                        # 单写者 Append-Only 流接收与 SQLite Delta 编译
│   │   ├── distiller/                       # 夜间调 DeepSeek API 合并夫妻双端事实、消歧冲突、提炼新热词
│   │   ├── mcpgate/                         # 统一 MCP 网关 (一期接 agy，二期接 baby-album)
│   │   └── storage/                         # SSD 热区与 HDD 凌晨 03:30 冷归档刷盘调度器 + CAS 附件去重
│   └── deploy/docker-compose.yml            # 含 json-file 10m×3 日志硬限额与 runtime/agent-host 联动编排
└── bakery/                        # [新增顶层目录] 运行在家里 Mac 上的离线重算力烘焙工具箱 (Python + MLX)
    ├── wechat_coldstart.py                  # 读取 Mac 微信 4.x 导出 JSON -> 按天切片调 DeepSeek 生成初始事实/事件/热词包
    ├── encode_voicepack.py                  # 将角色 5 段 4s 情绪参考干音预编码为 Qwen3-TTS .voicepack 特征包并推 NAS
    ├── prune_flux2_klein.py                 # 裁剪 FLUX.2 klein 的 Qwen3-4B 编码器第 28-36 层与 lm_head 并量化为 MLX int4
    └── extract_face_anchors.py              # InsightFace 提取爸妈与新生儿阶段人脸特征生成 face_anchors.bin
```

---

## 5. 核心接口契约与 SQLite 数据表结构（DDL）

### 5.1 iOS 原生通道契约：`dsh/mlx` 与 `dsh/mlx/events`
新增通道须同步登记到 `tooling/ios/CHANNEL_COVERAGE.md` 并通过 `tooling/ios/test-channel-contract.py` 校验：

* **MethodChannel (`dsh/mlx`) 核心方法**：
  * `getStatus() -> {loopbackPort: Int, loopbackToken: String, activeBrainSlot: "none"|"qwen35_4b"|"gemma4_e2b"|"flux2_klein", asrLoaded: Bool, ttsLoaded: Bool, memoryFootprintMb: Int, thermalLevel: String, safeModeTripped: String?}`
  * `switchBrainSlot({slot: String, modelPath: String?}) -> {ok: Bool, loadMs: Int}`（内部自动完成旧槽位释放、`MLX.Memory.clearCache()`、`loading_guard` 写入与清除）
  * `startQuickVoiceCapture({hotwords: [String], contextPrompt: String, silentFeedback: Bool}) -> {captureId: String}`
  * `stopQuickVoiceCapture({captureId: String}) -> {transcript: String, pinyinCandidates: [[String: String]], durationMs: Int}`
  * `speakTtsChunk({utteranceId: String, text: String, voicepackPath: String?, emotion: String, styleInstruction: String?, preferSystemFallback: Bool}) -> {ok: Bool}`
  * `stopTts()`
  * `encodeCustomVoicepack({rawPcmPath: String, emotionTag: String, outputVoicepackPath: String}) -> {ok: Bool}`（内部自动暂卸主脑防 OOM）
  * `generateImage({prompt: String, refImagePaths: [String], width: Int, height: Int, steps: Int}) -> {imagePath: String, sha256: String, elapsedMs: Int}`
  * `embedAndDetectFaces({texts: [String]?, imagePath: String?}) -> {embeddings: [[Double]]?, detectedPersons: [[String: Any]]?}`
* **EventChannel (`dsh/mlx/events`) 推送事件**：
  * `{type: "asr_partial", captureId: String, text: String}`
  * `{type: "tts_progress", utteranceId: String, state: "first_audio"|"done"|"interrupted_route_change"}`
  * `{type: "flux_step", step: Int, totalSteps: Int}`
  * `{type: "slot_evicted", reason: "background_timeout"|"thermal_critical"|"memory_warning"}`

### 5.2 移动端与 NAS 核心 SQLite 表结构（DDL）

```sql
-- SQLite 初始化必配参数（移动端与 NAS 热库均适用）
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA auto_vacuum = INCREMENTAL;
PRAGMA foreign_keys = ON;

-- 1. L0 单写者原始不可变事件流（防丢底线；收到 NAS ack 满 14 天后移动端自动裁剪）
CREATE TABLE IF NOT EXISTS raw_events (
    device_id       TEXT NOT NULL,               -- 'dev_husband' | 'dev_wife' | 'hub_nas'
    seq             INTEGER NOT NULL,            -- 单设备严格单调递增序号 1, 2, 3...
    hub_seq         INTEGER NOT NULL DEFAULT 0,  -- NAS 全局单调入库序号（消除多端 seq 大小不一的因果倒置）
    event_id        TEXT NOT NULL UNIQUE,        -- UUIDv7
    scope           TEXT NOT NULL,               -- 'real:family' | 'real:husband' | 'real:wife'
    kind            TEXT NOT NULL,               -- 'voice_note' | 'chat_turn' | 'share_url' | 'photo_note' | 'card_upsert' | 'card_delete' | 'lexicon_upsert' | 'lexicon_fix' | 'face_anchor_upsert'
    payload_json    TEXT NOT NULL,               -- 原文、结构化写穿负载、附件 sha256 引用、时间戳与时区偏移
    created_at_ms   INTEGER NOT NULL,
    nas_acked       INTEGER NOT NULL DEFAULT 0,  -- 0: 待同步, 1: NAS 已持久化确认
    local_distilled INTEGER NOT NULL DEFAULT 0,  -- 0: 待手机端 LocalKbDistiller 蒸馏, 1: 已本地整理
    PRIMARY KEY (device_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_raw_events_unacked ON raw_events(nas_acked, created_at_ms);
CREATE INDEX IF NOT EXISTS idx_raw_events_hub_seq ON raw_events(hub_seq);

-- 2. L2 09s 证据锚定家庭知识记忆卡（独立模式本地即时写穿，延迟接入 NAS 后按 (updated_at_ms, current_basis_seq) 无损合并）
CREATE TABLE IF NOT EXISTS memory_cards (
    card_id             TEXT PRIMARY KEY,
    scope               TEXT NOT NULL,           -- 'real:family' | 'real:husband' | 'real:wife'
    kind                TEXT NOT NULL,           -- 'fact' | 'preference' | 'episode'
    status              TEXT NOT NULL DEFAULT 'current', -- 'current' | 'past' | 'withdrawn' | 'archived'
    row_rev             INTEGER NOT NULL DEFAULT 1,
    current_basis_seq   INTEGER NOT NULL,        -- 独立模式为 0；NAS 同步后绑定全局单调 hub_seq，冲突比较优先 updated_at_ms，同毫秒再比正 hub_seq
    title               TEXT NOT NULL,
    body_text           TEXT NOT NULL,
    keywords_json       TEXT NOT NULL,           -- JSON string array (同时供 ASR 话题热词激活)
    evidence_json       TEXT NOT NULL,           -- [{event_id, quote, said_at_ms}] 强制原文锚点
    pinned              INTEGER NOT NULL DEFAULT 0,
    expires_at_ms       INTEGER,                 -- 短效信息 (取件码/临时日程) TTL 自动转 past
    updated_at_ms       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_memory_scope_status ON memory_cards(scope, status, expires_at_ms);

-- FTS5 全文精确索引（专搜药名、单号、车位、生僻人名）
CREATE VIRTUAL TABLE IF NOT EXISTS memory_cards_fts USING fts5(
    card_id UNINDEXED,
    scope UNINDEXED,
    title,
    body_text,
    keywords_json,
    tokenize = 'unicode61'
);
-- 注：向量表 memory_cards_vec 使用 sqlite-vec (vec0, float[512] 对应 bge-small-zh-v1.5)

-- 3. 家庭动态演进热词与同音纠错词典（驱动三层上下文 ASR）
CREATE TABLE IF NOT EXISTS lexicon_entries (
    term            TEXT PRIMARY KEY,            -- 标准写法，如 '伊可新'、'botmux'、宝宝小名
    scope           TEXT NOT NULL DEFAULT 'real:family',
    category        TEXT NOT NULL,               -- 'person' | 'baby_med' | 'tech' | 'place' | 'custom'
    pinyin_norm     TEXT NOT NULL,               -- 归一化无调拼音，如 'yikexin'，供 <2ms 近音编辑距离匹配
    wrong_aliases   TEXT NOT NULL DEFAULT '[]',  -- 曾被识别错的写法 JSON 数组，如 '["一棵心","依可欣"]'
    logit_boost     REAL NOT NULL DEFAULT 2.0,   -- Token-ID Trie 解码偏置权重 (1.0 ~ 3.5)
    hit_count       INTEGER NOT NULL DEFAULT 1,
    updated_at_ms   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_lexicon_pinyin ON lexicon_entries(pinyin_norm);

-- 4. 多模态动态人脸锚点表（支持 20+ 天新生儿按半月龄滚动追加锚点）
CREATE TABLE IF NOT EXISTS face_anchors (
    anchor_id       TEXT PRIMARY KEY,
    person_id       TEXT NOT NULL,               -- 'husband' | 'wife' | 'baby'
    display_name    TEXT NOT NULL,
    age_stage_tag   TEXT,                        -- 宝宝专属，如 'day_20'、'day_35'、'day_50'
    embedding_f32   BLOB NOT NULL,               -- 512 维 L2 归一化 float32 (2048 Bytes)
    created_at_ms   INTEGER NOT NULL,
    active          INTEGER NOT NULL DEFAULT 1
);

-- 5. 可离线排队的 NAS MCP 工具目录与发件箱
CREATE TABLE IF NOT EXISTS mcp_tools_catalog (
    tool_name           TEXT PRIMARY KEY,        -- 如 'agy.dispatch_coding_task'
    server_id           TEXT NOT NULL,
    delivery_mode       TEXT NOT NULL,           -- 'nas_queueable' | 'nas_realtime'
    description         TEXT NOT NULL,
    input_schema_json   TEXT NOT NULL,
    embedding_f32       BLOB NOT NULL,           -- 供本地 <3ms Top-K 动态挂载筛选
    enabled             INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS mcp_outbox (
    job_id          TEXT PRIMARY KEY,
    tool_name       TEXT NOT NULL,
    args_json       TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'queued', -- 'queued' | 'running' | 'done' | 'need_decision' | 'failed'
    result_summary  TEXT,
    created_at_ms   INTEGER NOT NULL,
    updated_at_ms   INTEGER NOT NULL
);

-- 6. 同步水位游标表
CREATE TABLE IF NOT EXISTS sync_cursors (
    peer_id         TEXT PRIMARY KEY,
    last_pulled_seq INTEGER NOT NULL DEFAULT 0,
    last_pushed_seq INTEGER NOT NULL DEFAULT 0,
    kb_revision     INTEGER NOT NULL DEFAULT 0,
    synced_at_ms    INTEGER NOT NULL DEFAULT 0
);
```

### 5.3 手机 ⇄ 绿联 NAS 同步协议（`/family/v1/*`）
`EndpointResolver` 优先发现局域网 `_familyai._tcp.local.`（携带设备预配对的 `HMAC/Bearer` 密钥），连上后执行一次轻量四步握手：
1. `POST /family/v1/sync/handshake`：上传本机 `{device_id, local_head_seq, kb_revision, lexicon_ts, voicepacks_manifest_hash, pending_outbox_count}`，NAS 返回差量清单。
2. `POST /family/v1/sync/push`：批量上传 `seq > nas_known_seq` 的 `raw_events` 以及 `mcp_outbox` 中 `state == 'queued'` 的离线 MCP 任务；原子落盘后 NAS 返回 `{acked_seq}`（手机据此更新 `nas_acked = 1`）。附件走 `PUT /family/v1/assets/:sha256`（若 NAS 已存在同哈希文件直接秒传返回 `200 AlreadyExists`）。
3. `GET /family/v1/sync/pull?since_rev=<kb_revision>&scopes=real:family,real:husband`：拉取夜间蒸馏后的最新 `memory_cards` 增量、合并后的 `lexicon_entries`、最新 `face_anchors`、更新的 `mcp_tools_catalog` 以及后台 MCP 任务（如 `agy` 任务完成或等待拍板 `asks`）的最新状态回执。
4. **静态大包按需拉取**：`GET /family/v1/static/models/manifest.json` 与 `/family/v1/static/voicepacks/manifest.json`（支持 HTTP `Range` 断点续传 + `.tmp` 下载完强校验 `SHA-256` 后原子 `rename`）。

### 5.4 `.voicepack` 预编码多情绪音色包格式规范
```text
<character_or_speaker_id>.voicepack/
├── manifest.json          # {speakerId, displayName, model: "Qwen3-TTS-12Hz-0.6B", sampleRate: 24000, emotions: [...]}
├── neutral.safetensors    # 预提取的 Speaker & Acoustic Prompt Conditioning 张量 (~40-80 KB)
├── gentle_whisper.safetensors
├── cheerful.safetensors
├── teasing.safetensors
└── emotional.safetensors
```

---

## 6. 绿联 NAS 低负载服务（`family-hub` + `familyctl`）与 Mac 烘焙工坊

### 6.1 绿联 NAS 端设计（常驻内存 `< 50 MB`，CPU 平时 `0%`）
* **为什么用纯 Go 写 `family-hub`**：绿联 NAS 硬件一般且已跑了多个容器，`family-hub` 编译为单个静态 Go 二进制，不加载任何 PyTorch/Python 运行时，所有智能文本整理均通过异步调用云端 **DeepSeek API** 完成。
* **每日凌晨 `03:15` 夜间记忆新陈代谢流水线（`internal/distiller`）**：
  1. 捞取夫妻双端当日新增的所有 `raw_events`；
  2. 按 `scope` 分批调用 DeepSeek API（严格执行 `09s` JSON Schema 校验：校核 `quote` 原文证据、处理新旧状态更替如尿不湿换码、为临时事项打 `expires_at_ms` TTL、抽取新出现的专有名词追加进 `lexicon_entries`）；
  3. 递增 `kb_revision`；
  4. **凌晨 `03:30` 冷归档刷盘**：将热区 SQLite 做一次在线一致性备份 + `zstd` 压缩（`.sqlite.zst`），连同当日新增原图与导出的 Markdown 可读归档一次性批量写入 HDD 冷存储池。
* **`familyctl`（SSH 交互式终端控制台）+ `:8090` 极简审核微页面**：
  * 从家里 Mac `ssh nas` 执行 `familyctl`（基于 Go `BubbleTea`）：
    * `familyctl status / doctor [--prune]`：一屏巡检 SSD/HDD 容量、容器日志健康度、双机同步游标、当月 DeepSeek API 账单、清理孤儿缓存；
    * `familyctl kb`：检索、增删改家庭知识卡、手动重跑某天蒸馏；
    * `familyctl lexicon`：查看/编辑全家热词与同音纠错映射；
    * `familyctl mcp`：启用/停用后端 MCP 服务（一期对接同机 `dsh-go/runtime/agent-host` 从而操控 `agy` 与 `dsh`；二期挂载 `baby-album` API）；
    * `familyctl dist`：设置某个模型或 `.voicepack` 是否自动同步给老公/老婆手机。
  * 同一个 `family-hub` 进程顺带在局域网 `:8090` 提供零外部依赖的嵌入式单页 HTML（`go:embed`），仅用于两件 SSH 纯文本不擅长的事：**看缩略图点选确认小宝宝最新半月龄人脸锚点**、**点击试听 `.voicepack` 各情绪音频效果**。

### 6.2 家里 Mac 端 `bakery/` 离线烘焙脚本规范
1. **`wechat_coldstart.py`（微信 4.x 历史冷启动）**：用户将 iPhone 微信关键聊天（夫妻私聊、家庭群）迁移至 Mac 微信并使用本地解密工具（如 `chatlog`）导出 JSON 后，本脚本自动过滤表情占位符/水话，按「自然日 + 30 分钟静默分段」调用 DeepSeek API 提纯出初始 `family_facts`、`family_episodes` 与 `family_lexicon`，一键推送导入 NAS `family-hub`。
2. **`encode_voicepack.py`**：输入一个包含 5 段 `≤ 4.5s` 干音 `.wav` 的文件夹，调用 Mac MLX 跑 `Qwen3-TTS-12Hz-0.6B` 编码器生成 `.voicepack` 目录并上传至 NAS 分发库。
3. **`prune_flux2_klein.py`**（可选 Mac 烘焙 NAS 覆盖包）：读取 `FLUX.2-klein-4B` 官方权重，剥离 `Qwen3-4B` Text Encoder 第 28~36 层及 `lm_head`，输出 4-bit MLX 格式权重包推送至 NAS `/family_ai/models/flux2-klein-4b-pruned-4bit/`；独立手机端默认直接从公网拉取 `mlx-community/FLUX.2-klein-4B-4bit`。
4. **`extract_face_anchors.py`**：输入爸妈及宝宝近期清晰照片，用 `InsightFace` 提取归一化 512 维向量上传至 NAS `face_anchors` 表。

---

## 7. 生产级温控、零垃圾存储治理与自愈护栏（硬性验收指标）

```mermaid
stateDiagram-v2
    [*] --> CoolNormal: 启动 / nominal 或充电 fair
    CoolNormal --> WarmThrottled: thermalState == serious 或 低电量模式开启
    WarmThrottled --> CriticalHot: thermalState == critical
    CriticalHot --> WarmThrottled: 降回 serious 且维持 60s
    WarmThrottled --> CoolNormal: 降回 nominal/fair 且单调时钟持续满 30s (防抖迟滞)

    state CoolNormal {
        [*] --> FullLocal: 本地 Qwen3.5/Gemma4 + 本地 Qwen3-TTS + 允许本地 FLUX 生图
    }
    state WarmThrottled {
        [*] --> HybridCool: 关高刷毛玻璃 + TTS 自动切系统 .premium + 有网时对话静默切云端 deepseek-flash
    }
    state CriticalHot {
        [*] --> CloudSafe: 主动卸载全部本地 MLX 权重清显存 + 纯云端 API + 系统听写/朗读
    }
```

### 7.1 必须落实的 6 条防发热与省电代码不变量
1. **静态前缀零动态字符**：System Prompt 严禁包含当前时分秒或随机 UUID，确保同一会话驻留期内 `mlx-swift-lm` 的 `PromptCache` 100% 命中，多轮对话每轮仅 Prefill 新增的几十个 Token。
2. **`willResignActive` 同步排空 GPU + 后台 25 秒 `beginBackgroundTask` 纯 CPU 卸模回落 `~45MB` 空壳**：
   * 在 **`willResignActiveNotification`（`scenePhase == .inactive`）** 阶段立刻置位原子中断标志（`isGpuExecutionAllowed = false`）并同步等待当前单个 Token / DiT step 的 `MLX.Stream.synchronize()` 排空，确保进入 `didEnterBackground` 时 Metal GPU 队列 100% 空闲（杜绝 `kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted` `SIGABRT` 闪退）；
   * 在 `didEnterBackground` 中调用 `UIApplication.shared.beginBackgroundTask(withName:expirationHandler:)`，在 25 秒或 `expirationHandler` 回调时执行权重纯 CPU 内存释放（严禁在后台触发任何 Metal Kernel）并 `endBackgroundTask`，让 App 被 iOS 冻结在 **0% CPU / 0mW 耗电** 且不易被 Jetsam 杀后台。
3. **33ms (30fps) 流式 UI 节流**：模型每秒吐 40+ Token 时，UI 层按 `33ms` 帧窗口合并文本增量，配合 `ChatRowsCache` 仅重绘末行气泡；`120Hz` ProMotion 仅在手指滚动与转场动画时激活。
4. **音频硬件即用即停**：严禁后台常驻麦克风监听；松手且 VAD 静音 `1.0s` 后立即 `audioEngine.stop()` 并释放硬件会话；**蓝牙耳机断开（`routeChangeNotification == .oldDeviceUnavailable`）毫秒级暂停 TTS 外放**（防半夜惊醒宝宝）。
5. **复读死循环硬熔断**：本地解码循环检测连续 3 次 6-gram 重复立即终止生成；助手 `max_tokens` 默认锁 `300`，酒馆锁 `600`。
6. **C++ 崩溃死循环熔断器（`loading_guard`）**：每次 `loadModel` 前写 `UserDefaults` 标志位并 `synchronize`，首帧推理完成后清除；若上次死在加载途中，下次启动自动进入 Safe Mode 跳过该本地模型、无感回退云端 DeepSeek API 并提示重校验模型文件。
7. **`Gemma 4 E2B` 端侧接线铁律（`mlx-swift-lm 3.33.0`）**：
   * **工厂限定**：`.gemma4_e2b` 必须严格经由 **`MLXLLM.LLMModelFactory.shared`** 加载（**严禁**使用 `MLXVLM.VLMModelFactory`），由 `Gemma4Model.sanitize(weights:)` 自动剥离 `vision_tower` + `audio_tower` + 20 层冗余共享 KV 投影，将活跃占用压至 `~2.60 GB`。
   * **PLE `mmap` 与 256 MB 缓存上限**：严禁在加载期主动触碰/预热全部 `embed_tokens_per_layer` 页；`.gemma4_e2b` 槽位固定设置 `MLX.Memory.cacheLimit = 256 * 1024 * 1024`（`256 MB`），为冷 PLE 按需缺页留足统一内存余量。
   * **会话级混合 KV Cache 与分块 Prefill**：复用 `model.newCache(parameters:)` 返回的 `[any KVCache]`（`28` 层 `RotatingKVCache(512)` + `7` 层全局 MQA，`num_kv_shared_layers = 20`）跨多轮酒馆对话持久化，并设置 `prefillStepSize = 512` 避免长角色卡 Prefill 触发 Metal 命令缓冲尖峰。

### 7.2 双端“零垃圾越堆越多”硬配额表（跑三年无需人工清垃圾）

| 存储位置与数据类型 | 物理硬上限 / 淘汰机制 | 自动执行时机 |
| :--- | :--- | :--- |
| **手机 App 诊断日志** | **`2 × 5 MB` 环形滚动文件**（生产态禁记 Prompt/正文/SSE 原流，入口正则抹除一切 Key） | 写入时实时轮转覆写 |
| **手机 ASR / TTS 音频流** | **0 磁盘临时文件**（全程内存 `RingBuffer` 裸 PCM 传递） | 实时内存循环复用 |
| **手机 `tmp/` 与 `ShareInbox/`** | 超过 **24 小时** 的残余分享件、`.part` 半截下载包无条件物理删除 | 每次 App 冷启动 `5ms` 异步清扫 |
| **手机 SQLite `raw_events` (L0)** | 满足 `nas_acked = 1` 且满 **14 天** 的历史原始流水自动 `DELETE` | 夜间充电 `BGProcessingTask` 同步完成后 |
| **手机本地图片/生图缓存** | **`1 GB` LRU 上限**；已同步 NAS 且满 **30 天** 的原图自动降级为 `30 KB` 的 `256px` WebP 缩略图 | 夜间 `BGProcessingTask` 收尾 |
| **手机 SQLite WAL 与碎片** | 执行 `PRAGMA wal_checkpoint(TRUNCATE);`（强制 `-wal` 归零）+ `PRAGMA incremental_vacuum(500);` | 每次夜间同步收尾自动执行 |
| **绿联 NAS 热区 vs 冷区** | 若配置双路径：活跃 DB/同步流/日志/`.voicepack` 与 `manifest.json` 全走 **SSD 热路径**；**HDD 冷路径**仅存大模型冷文件并在每天 `03:30` 批量刷盘一次保机械盘休眠（若仅单盘则启用内存写缓冲每 15 分钟聚合刷盘） | `family-hub` 存储层定时调度 |
| **绿联 NAS Docker 容器日志** | `docker-compose` 强制 `max-size: "10m"`, `max-file: "3"`（单容器封顶 `30 MB`） | Docker 守护进程自动轮转 |
| **绿联 NAS 内部报错与账单明细** | 报错按 `fingerprint` 哈希去重计数；Token 与同步流水满 **30 天** 折叠为月度汇总行 | 每日 `03:25` 定时 GC 协程 |
| **绿联 NAS 冷备份快照** | `.sqlite.zst` 按 **GFS（7 日 + 4 周 + 12 月）** 保留，超期自动清理；附件按 `SHA-256` CAS 单份去重存储 | 每日 `03:35` 归档收尾 |

---

## 8. 配置文件模板参考（NAS `config.yaml`）

```yaml
server:
  listen_addr: "0.0.0.0:8090"
  mdns_service: "_familyai._tcp"
  review_passcode: "${REVIEW_ADMIN_PASSCODE}" # :8090 审核微页独立口令，登录签发 HttpOnly Cookie
  auth_tokens:
    dev_husband:
      token: "${HUSBAND_DEVICE_TOKEN}"
      allowed_scopes: ["real:family", "real:husband"]
    dev_wife:
      token: "${WIFE_DEVICE_TOKEN}"
      allowed_scopes: ["real:family", "real:wife"]

storage:
  # 若绿联 NAS 有 M.2 SSD 存储池，指向 SSD 路径（.voicepack 与 manifest.json 同样落在 hot_ssd_dir 下防唤醒 HDD）
  hot_ssd_dir: "/volume_ssd/family_ai/hot"
  cold_hdd_dir: "/volume_hdd/family_ai/archive"
  models_static_dir: "/volume_hdd/family_ai/models"
  coalesce_writes_single_disk: false
  daily_cold_flush_cron: "30 3 * * *"

deepseek:
  base_url: "https://api.deepseek.com/anthropic"
  api_key: "${DEEPSEEK_API_KEY}"
  distill_model: "deepseek-flash"
  distill_cron: "15 3 * * *"

mcp_upstreams:
  - id: "agy"
    endpoint: "http://127.0.0.1:7890/mcp/agy"
    token: "${DSH_AGENT_HOST_MCP_TOKEN}"
    default_delivery: "nas_queueable"
    enabled: true
  - id: "baby_album"
    endpoint: "http://baby-album-app:3000/mcp"
    default_delivery: "nas_queueable"
    enabled: false # 二期一键开启，手机端自动同步发现
```

---

## 9. 面向 Remote AGY Session 的分阶段执行手册（Phase 0 ~ Phase 5）

请接手执行的 AGY Agent 严格按以下 6 个阶段顺序开发，**每完成一个 Phase 必须跑通对应的最小验收门禁（Gate）再进入下一阶段**：

### Phase 0：仓库初始化、`dsh-go` 无引擎轻量化裁剪与私有化换肤
* **任务**：
  1. 基于 `ccch1mneyyy/dsh-go` 建立工作分支，按 `ASSETS.md` 替换应用名称（如 `FamilyPocket`）、Bundle ID、App Group 与自有简洁图标，彻底移除统计上报。
  2. 配置无 NodeMobile 构建链路（不嵌入 `DshNodeHost` / `DshGuest`），修改 `root_gate.dart` 与 `slim_mode_state.dart`（默认关闭门廊、鲸屿、论坛、工坊、桌宠，新增「家人极简模式」开关）。
  3. 更新 `app/ios/Runner/Runner.entitlements`（开启 `increased-memory-limit`、`extended-virtual-addressing`、`AlarmKit`、本地网络 mDNS）。
* **验收门禁**：`cd app && flutter test test/arch/` 通过；`flutter build ios --simulator --debug` 在不执行 `prepare-engine.sh` 的前提下零报错编译启动。

### Phase 1：绿联 NAS 端 `nas-hub`（`family-hub` + `familyctl`）与 Mac `bakery` 工具链
* **任务**：
  1. 在 `nas-hub/` 用 Go 实现 `family-hub`（SQLite 表结构初始化、单写者 Append-Only 同步 API `/family/v1/sync/*`、CAS 附件上传下载、静态模型与 `.voicepack` Range 分发、凌晨 `03:15` DeepSeek `09s` 记忆蒸馏器、SSD/HDD 冷热刷盘与日志/快照 GC）。
  2. 用 Go `BubbleTea` 实现 `familyctl` SSH 控制台（`status/doctor`, `kb`, `lexicon`, `mcp`, `dist` 五大子命令）及 `:8090` 嵌入式人脸/音色审核微页，编写带日志 `10m×3` 硬限额的 `deploy/docker-compose.yml`（联动 `runtime/agent-host`）。
  3. 在 `bakery/` 编写 Mac 端的 `wechat_coldstart.py`、`encode_voicepack.py`、`prune_flux2_klein.py`、`extract_face_anchors.py`。
* **验收门禁**：`cd nas-hub && go test ./...` 全绿（含双设备并发 push、旧 `basis_seq` 防覆盖、14 天裁剪与 CAS 去重单测）；`familyctl doctor` 可正常输出诊断面板。

### Phase 2：iOS 原生 MLX 核心（8GB 槽位管理 + 回环服务 + Action Button 语音与三层上下文 ASR）
* **任务**：
  1. 在 `app/ios/Runner` 通过 Swift Package Manager 接入 `mlx-swift`、`mlx-swift-lm` 与 `mlx-audio-swift`。
  2. 实现 `MlxSlotManager.swift`（互斥主脑加载卸载、`MLX.Memory.cacheLimit` 管控、退后台 25s 自动卸模与前台在途任务即时取消、`loading_guard` 崩溃熔断器）与 `MlxLoopbackServer.swift`（`127.0.0.1` OpenAI/Anthropic 流式接口 + 静态前缀 `PromptCache` 锚定复用 + n-gram 复读截断）。
  3. 实现 `RingAudioBuffer.swift`、`QuickCaptureIntent`（Action Button `<150ms` 抢先录音掩盖模型加载 + 夜间静音双震动回执）及 `MlxAsrEngine.swift`（`Silero VAD` + `Qwen3-ASR-0.6B` + System Prompt 注入 + 解码期 Token-ID Trie 实时偏置）。
  4. 注册 `dsh/mlx` 通道并更新 `tooling/ios/CHANNEL_COVERAGE.md`。
* **验收门禁**：`python3 -B tooling/ios/test-channel-contract.py` 通过；Swift XCTest 验证槽位互斥切换内存不叠加、`loading_guard` 熔断生效、Trie 热词偏置对新词即时命中。

### Phase 3：家庭三分区知识库、回家无感同步、DeepSeek 委派联网与离线可排队 MCP
* **任务**：
  1. 在 `packages/dsh_client` 扩展 `09s` 记忆规则支持 `real:family` / `real:husband` / `real:wife`，在 `app/lib/family_kb/` 实现本地 SQLite `FTS5 + sqlite-vec`（调用原生 `CoreMlEmbedFace.swift` 的 `bge-small-zh` 与 `ArcFace` 动态人脸锚点识别）及 `<2ms` 拼音近音提示 + UI 手改错字负反馈回流。
  2. 实现 `EndpointResolver`（Bonjour mDNS + 静态 IP + 预留 Tailscale）与回家 Wi-Fi / 夜间充电 `BGProcessingTask` 自动双向同步（含已确认 14 天 L0 裁剪、`wal_checkpoint(TRUNCATE)`、24h 孤儿文件清扫）。
  3. 打通日常助手 `Qwen3.5-4B` 本机工具（`AlarmKit`、`EventKit`、快捷指令）、公网 DeepSeek API 委派（原生 `deepseek_web_search` / `deepseek_read_url` + 跨模型剥离 `thinking` 块）以及 Top-K 动态挂载的 `mcp_outbox` 离线排队回放（接通 NAS 上的 `agy` 派活并在 `dock_stack` 展示进度与拍板卡）。
* **验收门禁**：Dart 单测覆盖离线记 50 条流水 → 模拟连入 NAS Wi-Fi 追平游标 → `mcp_outbox` 自动投递 → 14 天前已确认 L0 自动瘦身全链路。

### Phase 4：酒馆模式深度接入、预编码情感克隆 TTS（`Qwen3-TTS-0.6B`）与本地生图（`FLUX.2 klein 4B`）
* **任务**：
  1. 将 `tavern_provider.dart` 默认主模型绑定至本地回环 `Gemma 4 E2B` 槽位，辅助模型（`auxiliary`）绑定至云端 `deepseek-flash`（离线时延迟批处理）。
  2. 实现 `MlxTtsEngine.swift`（`Qwen3-TTS-12Hz-0.6B` 消费预编码 `.voicepack` 流式出声 + 设置页暂卸主脑现场录 4 秒造音色包 + `Kokoro-82M` 轻量备选），改造 `read_aloud.dart` 解析 `[emo:...|style:...]` 标签、8 字首片即播与蓝牙断连毫秒级静音。
  3. 实现 `MlxFluxEngine.swift`（27 层剪枝编码器 → 4 步 DiT → `512×512` Tiled VAE 三段串行生图），打通日常助手 `HEADER-V1` 跳转生图与酒馆画布内直接生成场景/角色插画。
* **验收门禁**：`cd packages/dsh_tavern && dart test` 与 `cd app && flutter test test/tavern/ test/speech/` 全绿；实测或模拟生图三阶段峰值内存 `< 3.0 GB` 且切后台安全暂停不触发 Metal 崩溃。

### Phase 5：生产级四级温控联调、存储配额压测与双机打包签名交付
* **任务**：
  1. 联调 `PerformanceChannel.swift` 四级温控迟滞状态机（30s 单调时钟防抖）：验证注入 `.serious` 信号时自动关高刷毛玻璃、TTS 无感降级系统 `.premium`、有网对话自动切 `deepseek-flash`；注入 `.critical` 时主动卸载全部 MLX 权重。
  2. 验证 `2 × 5MB` 环形脱敏日志与 `1GB` 媒体 LRU 缩略图降级。
  3. 输出一键构建自签 IPA 脚本与绿联 NAS 一键部署说明文档，完成男主（标准全功能模式）与女主（精简家庭育儿模式）两套预设校核。
* **验收门禁**：全量 `flutter test`、`dart test`、`go test`、`test-channel-contract.py` 全绿，真机连续 20 轮混合交互（语音 + 检索 + 酒馆 + 生图）无 OOM、无后台崩溃、无未回收临时文件。

### Phase 6（可选热插拔演进 / Post-MVP Drop-In Upgrades）
以下三项升级完全复用现有 `127.0.0.1` 回环网关与 `ModelSourceResolver` 解耦边界，**零改动 Dart 业务逻辑与 SQLite Schema**，可按需独立开启：
1. **6.1 `apple-ane-aux`（iOS 26 `FoundationModels` ANE 离线辅助摘要）**：在 `MlxLoopbackServer.swift` 内通过 `#if canImport(FoundationModels)` + `if #available(iOS 26.0, *), SystemLanguageModel.default.isAvailable` 暴露虚拟模型 `"apple-ane-aux"`，为无网酒馆提供 0 App Jetsam、~1/13 GPU 能耗的离线回合整理。
2. **6.2 `bakery/bake_gemma4_qat_text.py`（官方 INT4 QAT + 去多模态塔 `2.60 GB` 瘦身包）**：从 `google/gemma-4-E2B-it-qat-mobile-transformers` 导出 4-bit MLX（`group_size=64`）并磁盘级剥离 `vision_tower.*` / `audio_tower.*`，立省 `946 MB` 下载与存储并提升中文 RP 人设稳定性。
3. **6.3 `QuantizedKVCache`（`kvBits: 8`）**：若真机酒馆长会话突破 `16k` 上下文，在 `MlxLoopbackServer.swift` 的 `GenerateParameters` 中开启 `kvBits: 8, kvGroupSize: 64` 即可单参数平滑启用。

