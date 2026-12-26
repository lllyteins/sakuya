// FamilyPocket settings (v3.0 Standalone-First):
// 1. Device preset & on-device MLX brains
// 2. Model source (auto / hf-mirror / HuggingFace / NAS-only) & local weights (download + delete)
// 3. Local Knowledge Base & Lexicon (counts, quick add, on-device/cloud local distillation)
// 4. Optional Home NAS sync (late-binding; quiet when unpaired, explicit Bonjour opt-in)

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../family_kb/family_cloud_permissions.dart';
import '../../family_kb/family_model_download.dart';
import '../../family_kb/family_providers.dart';
import '../../family_kb/local_kb_distiller.dart';
import '../../l10n/l10n.dart';
import '../../mlx/mlx_models.dart';
import '../../mlx/model_registry.dart';
import '../../state/family_presets.dart';
import '../../state/slim_mode_state.dart';
import '../../tavern/tavern_settings.dart';
import '../common/brief_notice.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock, FormFieldGroup;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

class FamilyPocketPage extends ConsumerStatefulWidget {
  const FamilyPocketPage({super.key});

  @override
  ConsumerState<FamilyPocketPage> createState() => _FamilyPocketPageState();
}

class _FamilyPocketPageState extends ConsumerState<FamilyPocketPage> {
  final _lan = TextEditingController();
  final _tailscale = TextEditingController();
  final _token = TextEditingController();
  bool _loaded = false;
  bool _saving = false;
  bool _distilling = false;
  bool _obscureToken = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    await ref.read(nasEndpointConfigProvider.notifier).ready;
    if (!mounted) return;
    final cfg = ref.read(nasEndpointConfigProvider);
    setState(() {
      _lan.text = cfg.lanUri?.toString() ?? '';
      _tailscale.text = cfg.tailscaleUri?.toString() ?? '';
      _token.text = cfg.bearerToken;
      _loaded = true;
    });
  }

  @override
  void dispose() {
    _lan.dispose();
    _tailscale.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_loaded || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(nasEndpointConfigProvider.notifier).save(
            lanUrl: _lan.text,
            tailscaleUrl: _tailscale.text,
            bearerToken: _token.text,
          );
      if (!mounted) return;
      setState(() => _saving = false);
      showBriefNotice(context, appL10n.commonSaved);
      if (isNasPaired(ref.read(nasEndpointConfigProvider))) {
        unawaited(ref.read(familySyncControllerProvider.notifier).syncIfHome());
      }
    } on FormatException catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = appL10n.commonSaveFailed;
        });
      }
    }
  }

  Future<void> _selectPreset(FamilyDevicePreset preset) async {
    await ref.read(familyDevicePresetProvider.notifier).select(preset);
    await ref.read(slimModeProvider.notifier).setFamilySimpleMode(preset.familySimpleMode);
  }

  Future<void> _showAddCardDialog() async {
    final titleCtrl = TextEditingController();
    final summaryCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('新增本机记忆卡', 'Add local memory card')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleCtrl,
              decoration: InputDecoration(hintText: _t('标题（例如：宝宝奶粉）', 'Title (e.g. Baby formula)')),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: summaryCtrl,
              maxLines: 3,
              decoration: InputDecoration(hintText: _t('内容摘要', 'Summary')),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t('取消', 'Cancel'))),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(_t('保存', 'Save'))),
        ],
      ),
    );
    final title = titleCtrl.text.trim();
    final summary = summaryCtrl.text.trim();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      titleCtrl.dispose();
      summaryCtrl.dispose();
    });
    if (confirmed != true || title.isEmpty || summary.isEmpty || !mounted) return;
    final preset = ref.read(familyDevicePresetProvider);
    final scope = preset.scopes.contains('real:family') ? 'real:family' : preset.scopes.first;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    ref.read(familyKbStoreProvider).saveLocalMemoryCard(
          deviceId: preset.deviceId,
          cardId: 'local_${preset.deviceId}_$nowMs',
          scope: scope,
          kind: 'fact',
          title: title,
          bodyText: summary,
          evidence: [
            {'quote': summary, 'source': 'manual'},
          ],
          nowMs: nowMs,
        );
    setState(() {});
    showBriefNotice(context, _t('已保存到本机知识库', 'Saved to local knowledge base'));
  }

  Future<void> _showAddLexiconDialog() async {
    final canonicalCtrl = TextEditingController();
    final aliasesCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('新增语音热词', 'Add voice hotword')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: canonicalCtrl,
              decoration: InputDecoration(hintText: _t('标准词（例如：糯米）', 'Canonical term')),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: aliasesCtrl,
              decoration: InputDecoration(hintText: _t('别名，逗号分隔（可选）', 'Aliases, comma-separated (optional)')),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(_t('取消', 'Cancel'))),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(_t('保存', 'Save'))),
        ],
      ),
    );
    final canonical = canonicalCtrl.text.trim();
    final aliases = aliasesCtrl.text
        .split(RegExp(r'[,，]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      canonicalCtrl.dispose();
      aliasesCtrl.dispose();
    });
    if (confirmed != true || canonical.isEmpty || !mounted) return;
    final preset = ref.read(familyDevicePresetProvider);
    final scope = preset.scopes.contains('real:family') ? 'real:family' : preset.scopes.first;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    ref.read(familyKbStoreProvider).saveLocalLexiconEntry(
          deviceId: preset.deviceId,
          term: canonical,
          pinyinNorm: canonical.toLowerCase(),
          scope: scope,
          wrongAliases: aliases,
          nowMs: nowMs,
        );
    setState(() {});
    showBriefNotice(context, _t('已添加到本机热词表', 'Added to local lexicon'));
  }

  Future<void> _runLocalDistill() async {
    if (_distilling) return;
    setState(() => _distilling = true);
    try {
      final count = await ref.read(localKbDistillerProvider).distillPendingLocally();
      if (!mounted) return;
      setState(() => _distilling = false);
      showBriefNotice(
        context,
        count > 0
            ? _t('已在本机整理出 $count 条记忆卡', 'Distilled $count memory card(s) locally')
            : _t('当前没有可整理的新记录（或尚未配置模型）', 'No pending notes to distill (or no model configured)'),
      );
    } catch (_) {
      if (mounted) {
        setState(() => _distilling = false);
        showBriefNotice(context, _t('本机整理失败', 'Local distillation failed'));
      }
    }
  }

  Widget _field(
    TextEditingController controller,
    String hint, {
    bool secret = false,
    bool url = false,
  }) {
    return TextField(
      controller: controller,
      enabled: _loaded && !_saving,
      obscureText: secret && _obscureToken,
      obscuringCharacter: '•',
      autocorrect: false,
      enableSuggestions: !secret,
      enableIMEPersonalizedLearning: !secret,
      keyboardType: secret ? TextInputType.visiblePassword : (url ? TextInputType.url : TextInputType.text),
      decoration: InputDecoration(
        hintText: hint,
        suffixIcon: secret
            ? IconButton(
                icon: Icon(_obscureToken ? AppIcons.showSecret : AppIcons.hideSecret, size: 20),
                onPressed: () => setState(() => _obscureToken = !_obscureToken),
              )
            : null,
      ),
    );
  }

  static String _t(String zh, String en) => AppLocale.isChinese ? zh : en;

  String _registryLabel(ModelRegistryPreference pref) => switch (pref) {
        ModelRegistryPreference.auto => _t('自动（NAS 优先 → 国内镜像 → 官方）', 'Auto (NAS → hf-mirror → HF)'),
        ModelRegistryPreference.hfMirror => _t('国内镜像（hf-mirror.com）', 'CN Mirror (hf-mirror.com)'),
        ModelRegistryPreference.huggingFace => _t('HuggingFace 官方（huggingface.co）', 'HuggingFace Official'),
        ModelRegistryPreference.nasOnly => _t('仅家里 NAS 静态目录', 'Home NAS only'),
      };

  String _modelStatus(FamilyModelDownload? status, {required bool verifiedOnDisk}) {
    final s = status ?? const FamilyModelDownload(modelId: '');
    if (s.status == FamilyModelDownloadStatus.downloading) {
      return s.totalBytes > 0
          ? '${((s.fraction ?? 0) * 100).floor()}% · ${(s.receivedBytes / (1024 * 1024)).toStringAsFixed(1)} / ${(s.totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
          : _t('下载中…', 'Downloading…');
    }
    if (s.status == FamilyModelDownloadStatus.failed) {
      return s.error ?? _t('下载失败', 'Download failed');
    }
    if (verifiedOnDisk || s.status == FamilyModelDownloadStatus.done) {
      return _t('已就绪（本机已校验）', 'Ready (verified on device)');
    }
    return _t('未下载', 'Not downloaded');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final cfg = ref.watch(nasEndpointConfigProvider);
    final nasPaired = isNasPaired(cfg);
    final preset = ref.watch(familyDevicePresetProvider);
    final outbox = ref.watch(familyOutboxProvider);
    final sync = ref.watch(familySyncControllerProvider);
    final preferOnDevice = ref.watch(familyPreferOnDeviceProvider);
    final mlxStatus = ref.watch(familyMlxStatusProvider).asData?.value;
    final localMind = ref.watch(familyLocalMindProvider);
    final tavernSettings = ref.watch(tavernSettingsProvider);
    final gemmaReady = ref.watch(familyGemma4ModelReadyProvider);
    final localWired = mlxStatus?.inferenceWired ?? false;
    final downloads = ref.watch(familyModelDownloadProvider);
    final registryPref = ref.watch(modelRegistryPreferenceProvider);
    final storageRoot = ref.watch(familyStorageRootProvider);
    final voicepackPath = ref.watch(familyVoicepackPathProvider);
    final mediaCache = ref.watch(mediaLruCacheProvider);
    final cloudPerms = ref.watch(familyCloudPermissionsProvider);
    final kbStore = ref.watch(familyKbStoreProvider);
    final cardCount = kbStore.listMemoryCards(scopes: preset.scopes, limit: 500).length;
    final lexiconCount = kbStore.listLexiconEntries(scopes: preset.scopes).length;

    final statusText = !nasPaired
        ? _t('本机独立运行中 · 未来接入 NAS 后可无损合并同步', 'Running standalone · Pair a NAS anytime for lossless sync')
        : sync.error != null
            ? sync.error!
            : sync.lastSyncedAt != null
                ? '${_t('上次同步', 'Last sync')} ${sync.lastSyncedAt!.toLocal().toString().substring(0, 19)}'
                : _t('已配对，尚未同步', 'Paired, not synced yet');

    final localStatus = mlxStatus == null
        ? _t('本地 MLX 不可用，自动使用云端模型', 'Local MLX unavailable; using cloud model')
        : !localWired
            ? _t('端侧推理尚未接入，当前使用云端模型', 'On-device inference is not wired yet; using cloud model')
            : localMind != null
                ? _t(
                    '本地回环 127.0.0.1:${mlxStatus.loopbackPort} · 温控 ${mlxStatus.thermalLevel}',
                    'Loopback 127.0.0.1:${mlxStatus.loopbackPort} · thermal ${mlxStatus.thermalLevel}',
                  )
                : mlxStatus.activeBrainSlot == 'gemma4_e2b' && tavernSettings.preferLocalGemma
                    ? _t(
                        '酒馆正在使用端侧 Gemma 4 E2B，离开酒馆后自动切回 Qwen3.5-4B',
                        'Tavern is using on-device Gemma 4 E2B; Qwen3.5-4B resumes after leaving Tavern',
                      )
                    : _t('当前未占用本地槽位，自动使用云端模型', 'No local slot active; using cloud model');

    return AppPage.list(
      title: _t('本机模型与家庭知识库', 'On-Device Models & Family KB'),
      subtitle: Text(_t(
        '独立自洽运行 · 模型直连下载 · 可选后期接入家里 NAS',
        'Standalone-first · Direct model downloads · Optional home NAS sync',
      )),
      children: [
        // 1. Device Preset & On-Device Brains
        SettingsSection(
          title: _t('设备预设与端侧模型', 'Device preset & on-device brains'),
          children: [
            for (final option in const [FamilyDevicePreset.husbandStandard, FamilyDevicePreset.wifeSimple])
              SettingsTile(
                key: ValueKey('family-preset-${option.deviceId}'),
                icon: option.familySimpleMode ? AppIcons.home : AppIcons.companionRoom,
                title: option == FamilyDevicePreset.wifeSimple
                    ? _t('女主极简模式', 'Wife simple mode')
                    : _t('男主标准模式', 'Husband standard mode'),
                subtitle: '${option.scopes.join(' / ')} · ${option.modelsToSync.length} models',
                trailing: Icon(
                  preset.deviceId == option.deviceId ? AppIcons.radioOn : AppIcons.radioOff,
                  size: 24,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                onTap: () => unawaited(_selectPreset(option)),
              ),
            SettingsSwitchTile(
              key: const ValueKey('family-prefer-on-device'),
              icon: AppIcons.companionRoom,
              title: _t('优先使用端侧 Qwen3.5-4B', 'Prefer on-device Qwen3.5-4B'),
              subtitle: localStatus,
              value: preferOnDevice,
              onChanged: localWired
                  ? (value) => unawaited(ref.read(familyPreferOnDeviceProvider.notifier).set(value))
                  : null,
            ),
            if (!preset.familySimpleMode)
              SettingsSwitchTile(
                key: const ValueKey('family-prefer-local-gemma'),
                icon: AppIcons.tavern,
                title: _t('酒馆优先使用端侧 Gemma 4 E2B', 'Prefer on-device Gemma 4 E2B for Tavern'),
                subtitle: !localWired
                    ? _t('端侧推理尚未接入，当前使用云端模型', 'On-device inference is not wired yet; using cloud model')
                    : gemmaReady
                        ? _t(
                            '本地模型已就绪；进入酒馆时自动切换，关闭时使用云端模型',
                            'Local weights verified; switches on entering Tavern, cloud when off',
                          )
                        : _t(
                            '请先下载 mlx-community/gemma-4-e2b-it-4bit',
                            'Download mlx-community/gemma-4-e2b-it-4bit first',
                          ),
                value: tavernSettings.preferLocalGemma,
                onChanged: localWired
                    ? (value) => unawaited(ref.read(tavernSettingsProvider.notifier).setPreferLocalGemma(value))
                    : null,
              ),
            InfoRow(
              label: _t('语音包目录', 'Voicepack dir'),
              value: voicepackPath ?? l10n.commonNotSet,
            ),
          ],
        ),

        // 2. Model Source & Local Weights
        SettingsSection(
          title: _t('模型来源与本地权重', 'Model source & local weights'),
          footer: Text(_t(
            '无需 NAS 即可直接从 HuggingFace / 国内镜像下载并校验权重；点击右侧垃圾桶可释放空间。',
            'Downloads verified MLX weights directly from HuggingFace or mirrors without a NAS; tap delete to free space.',
          )),
          children: [
            for (final pref in ModelRegistryPreference.values)
              SettingsTile(
                key: ValueKey('family-model-registry-${pref.name}'),
                icon: AppIcons.cloud,
                title: _registryLabel(pref),
                trailing: Icon(
                  registryPref == pref ? AppIcons.radioOn : AppIcons.radioOff,
                  size: 22,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                onTap: () => unawaited(ref.read(modelRegistryPreferenceProvider.notifier).setPreference(pref)),
              ),
            for (final modelId in preset.modelsToSync)
              Builder(
                builder: (context) {
                  final status = downloads[modelId];
                  final downloading = status?.status == FamilyModelDownloadStatus.downloading;
                  final verified = !downloading && hasVerifiedMlxModel(storageRoot, modelId);
                  return SettingsTile(
                    key: ValueKey('family-model-$modelId'),
                    icon: AppIcons.fetchModels,
                    title: modelId,
                    subtitle: _modelStatus(status, verifiedOnDisk: verified),
                    trailing: downloading
                        ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : verified
                            ? IconButton(
                                key: ValueKey('family-model-delete-$modelId'),
                                icon: const Icon(AppIcons.delete, size: 20),
                                tooltip: _t('删除本地权重', 'Delete local weights'),
                                onPressed: () async {
                                  await ref.read(familyModelDownloadProvider.notifier).deleteLocalModel(modelId);
                                  if (mounted) setState(() {});
                                },
                              )
                            : const Icon(AppIcons.download, size: 20),
                    onTap: downloading
                        ? null
                        : () => unawaited(ref.read(familyModelDownloadProvider.notifier).download(modelId)),
                  );
                },
              ),
          ],
        ),

        // 3. Local Knowledge Base & Lexicon
        SettingsSection(
          title: _t('本机知识库与热词', 'Local knowledge base & lexicon'),
          footer: Text(_t(
            '所有记忆卡与语音热词直接保存在本机 SQLite，无需 NAS 即可检索与使用。',
            'Memory cards and voice hotwords are stored in local SQLite and work fully offline without a NAS.',
          )),
          children: [
            InfoRow(
              label: _t('本机记忆卡', 'Local memory cards'),
              value: '$cardCount',
            ),
            InfoRow(
              label: _t('本机热词表', 'Local hotwords'),
              value: '$lexiconCount',
            ),
            SettingsTile(
              key: const ValueKey('family-kb-add-card'),
              icon: AppIcons.add,
              title: _t('新增本机记忆卡', 'Add local memory card'),
              onTap: () => unawaited(_showAddCardDialog()),
            ),
            SettingsTile(
              key: const ValueKey('family-kb-add-lexicon'),
              icon: AppIcons.bookmark,
              title: _t('新增语音热词', 'Add voice hotword'),
              onTap: () => unawaited(_showAddLexiconDialog()),
            ),
            SettingsTile(
              key: const ValueKey('family-kb-distill-now'),
              icon: AppIcons.askAi,
              title: _t('立即本机整理记忆', 'Distill pending notes locally'),
              subtitle: _t('把待整理的语音/日记摘要为可检索记忆卡', 'Summarize pending notes into searchable cards'),
              trailing: _distilling
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : null,
              onTap: _distilling ? null : () => unawaited(_runLocalDistill()),
            ),
          ],
        ),

        // 3b. Optional Cloud DeepSeek Permissions
        SettingsSection(
          title: _t('云端 DeepSeek 权限（可选）', 'Cloud DeepSeek permissions (optional)'),
          footer: Text(_t(
            '配置 API Key 仅代表可选连接能力，不会默认上传日常对话、夜间原始记录或酒馆摘要；以下开关均需显式授权。',
            'Storing an API key never uploads everyday chat, nightly raw notes, or Tavern summaries unless explicitly enabled below.',
          )),
          children: [
            SettingsSwitchTile(
              key: const ValueKey('family-cloud-allow-delegate'),
              icon: AppIcons.askAi,
              title: _t('允许难题委派 DeepSeek', 'Allow hard-question DeepSeek delegation'),
              value: cloudPerms.allowDelegate,
              onChanged: (v) => unawaited(ref.read(familyCloudPermissionsProvider.notifier).update(allowDelegate: v)),
            ),
            SettingsSwitchTile(
              key: const ValueKey('family-cloud-allow-web'),
              icon: AppIcons.webSearch,
              title: _t('允许委派时联网查证', 'Allow real-time web lookup on delegation'),
              value: cloudPerms.allowWebLookup,
              onChanged: (v) => unawaited(ref.read(familyCloudPermissionsProvider.notifier).update(allowWebLookup: v)),
            ),
            SettingsSwitchTile(
              key: const ValueKey('family-cloud-allow-thermal'),
              icon: AppIcons.caution,
              title: _t('机身过热时允许自动回退云端', 'Allow automatic cloud fallback when overheating'),
              value: cloudPerms.allowThermalFallback,
              onChanged: (v) =>
                  unawaited(ref.read(familyCloudPermissionsProvider.notifier).update(allowThermalFallback: v)),
            ),
            if (!preset.familySimpleMode)
              SettingsSwitchTile(
                key: const ValueKey('family-cloud-allow-tavern-aux'),
                icon: AppIcons.tavern,
                title: _t('允许酒馆导演/摘要使用云端辅助', 'Allow cloud auxiliary for Tavern director/summaries'),
                subtitle: _t('关闭时离线或无授权直接跳过，绝不重复占用本机 Gemma', 'When off, skips auxiliary work instead of running Gemma twice'),
                value: cloudPerms.allowTavernAuxiliary,
                onChanged: (v) =>
                    unawaited(ref.read(familyCloudPermissionsProvider.notifier).update(allowTavernAuxiliary: v)),
              ),
            SettingsSwitchTile(
              key: const ValueKey('family-cloud-allow-distill'),
              icon: AppIcons.cloud,
              title: _t('本机模型不可用时允许云端整理记忆', 'Allow cloud distillation when local MLX is unavailable'),
              value: cloudPerms.allowLocalDistill,
              onChanged: (v) =>
                  unawaited(ref.read(familyCloudPermissionsProvider.notifier).update(allowLocalDistill: v)),
            ),
          ],
        ),

        // 4. Optional Home NAS Sync (Late-Binding)
        SettingsSection(
          title: _t('家庭 NAS 同步（可选 · 后期接入）', 'Home NAS sync (optional · late-binding)'),
          footer: Text(_t(
            '未配置 NAS 时不会在后台探测局域网或报错；未来接入绿联 NAS 后，本机历史记录会自动无损合并。',
            'When unpaired, no LAN probes or sync errors occur. Pair a home NAS later to merge local history losslessly.',
          )),
          children: [
            SettingsTile(
              key: const ValueKey('family-sync-now'),
              icon: AppIcons.refresh,
              title: _t('同步状态', 'Sync status'),
              subtitle: statusText,
              trailing: sync.syncing
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : null,
              onTap: (!nasPaired || sync.syncing)
                  ? null
                  : () => unawaited(ref.read(familySyncControllerProvider.notifier).syncNow()),
            ),
            SettingsSwitchTile(
              key: const ValueKey('family-nas-auto-discover'),
              icon: AppIcons.web,
              title: _t('启用局域网 Bonjour 自动发现', 'Enable LAN Bonjour auto-discovery'),
              subtitle: _t('仅在家里已部署 family-hub 时开启', 'Enable only when family-hub is running on your LAN'),
              value: cfg.autoDiscoverLan,
              onChanged: (value) => unawaited(ref.read(nasEndpointConfigProvider.notifier).setAutoDiscoverLan(value)),
            ),
            FormFieldGroup(
              children: [
                FormFieldBlock(
                  label: _t('局域网地址', 'LAN URL'),
                  helper: 'http://192.168.1.20:8090',
                  error: _error,
                  child: _field(_lan, 'http://192.168.1.20:8090', url: true),
                ),
                FormFieldBlock(
                  label: _t('Tailscale 地址（可选）', 'Tailscale URL (optional)'),
                  helper: _t('预留远程直连地址', 'Optional remote endpoint'),
                  child: _field(_tailscale, 'http://100.x.y.z:8090', url: true),
                ),
                FormFieldBlock(
                  label: l10n.mcpToken,
                  helper: _t('对应设备预设的 Bearer 令牌', 'Bearer token for the selected device preset'),
                  child: _field(_token, 'Bearer token', secret: true),
                ),
              ],
            ),
            SettingsTile(
              key: const ValueKey('family-nas-save'),
              icon: AppIcons.save,
              title: l10n.commonSave,
              trailing: _saving
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : null,
              onTap: _loaded && !_saving ? () => unawaited(_save()) : null,
            ),
            InfoRow(
              label: _t('离线 MCP 队列', 'Queued offline MCP'),
              value: '${outbox.length}',
            ),
            InfoRow(
              label: _t('媒体缓存目录', 'Media cache dir'),
              value: mediaCache.directory.path,
            ),
          ],
        ),
      ],
    );
  }
}
