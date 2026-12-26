// FamilyPocket settings: NAS pairing, device preset switching, local model
// downloads, on-device companion Qwen3.5-4B routing and FamilyKb sync status.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../family_kb/family_model_download.dart';
import '../../family_kb/family_providers.dart';
import '../../l10n/l10n.dart';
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
      unawaited(ref.read(familySyncControllerProvider.notifier).syncIfHome());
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

  String _modelStatus(FamilyModelDownload? status) {
    final s = status ?? const FamilyModelDownload(modelId: '');
    return switch (s.status) {
      FamilyModelDownloadStatus.idle => _t('未下载', 'Not downloaded'),
      FamilyModelDownloadStatus.downloading =>
        s.totalBytes > 0
            ? '${((s.fraction ?? 0) * 100).floor()}% · ${(s.receivedBytes / (1024 * 1024)).toStringAsFixed(1)} / ${(s.totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
            : _t('下载中…', 'Downloading…'),
      FamilyModelDownloadStatus.done => _t('已下载', 'Downloaded'),
      FamilyModelDownloadStatus.failed => s.error ?? _t('下载失败', 'Download failed'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final cfg = ref.watch(nasEndpointConfigProvider);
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
    final voicepackPath = ref.watch(familyVoicepackPathProvider);
    final mediaCache = ref.watch(mediaLruCacheProvider);
    final statusText = sync.error != null
        ? sync.error!
        : sync.lastSyncedAt != null
            ? '${_t('上次同步', 'Last sync')} ${sync.lastSyncedAt!.toLocal().toString().substring(0, 19)}'
            : (cfg.lanUri == null && cfg.tailscaleUri == null)
                ? _t('尚未配置 NAS 地址', 'NAS endpoint not configured')
                : _t('尚未同步', 'Not synced yet');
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
      title: _t('家庭协同', 'Family Sync'),
      subtitle: Text(_t('NAS 知识库、设备预设与端侧模型', 'NAS knowledge base, device preset and on-device models')),
      children: [
        SettingsSection(
          title: 'NAS',
          footer: Text(_t(
            '与家里 NAS 同步家庭知识库、离线 MCP 任务与模型资产；令牌保存在系统安全存储。',
            'Syncs the family knowledge base, offline MCP jobs and model assets with the NAS. The token is kept in secure storage.',
          )),
          children: [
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
          ],
        ),
        SettingsSection(
          title: _t('家庭同步', 'Family sync'),
          children: [
            SettingsTile(
              key: const ValueKey('family-sync-now'),
              icon: AppIcons.refresh,
              title: _t('立即同步', 'Sync now'),
              subtitle: statusText,
              trailing: sync.syncing
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : null,
              onTap: sync.syncing ? null : () => unawaited(ref.read(familySyncControllerProvider.notifier).syncNow()),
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
        SettingsSection(
          title: _t('设备预设', 'Device preset'),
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
          ],
        ),
        SettingsSection(
          title: _t('日常伙伴端侧模型', 'On-device companion'),
          children: [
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
                        : _t('请先下载 mlx-community/gemma-4-e2b-it-4bit', 'Download mlx-community/gemma-4-e2b-it-4bit first'),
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
        SettingsSection(
          title: _t('模型下载', 'Model downloads'),
          footer: Text(_t(
            '按当前设备预设从 NAS 静态目录下载模型并校验 SHA-256。',
            'Downloads the selected preset from the NAS static directory with SHA-256 verification.',
          )),
          children: [
            for (final modelId in preset.modelsToSync)
              Builder(
                builder: (context) {
                  final status = downloads[modelId];
                  final downloading = status?.status == FamilyModelDownloadStatus.downloading;
                  return SettingsTile(
                    key: ValueKey('family-model-$modelId'),
                    icon: AppIcons.fetchModels,
                    title: modelId,
                    subtitle: _modelStatus(status),
                    trailing: downloading
                        ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(AppIcons.download, size: 20),
                    onTap: downloading
                        ? null
                        : () => unawaited(ref.read(familyModelDownloadProvider.notifier).download(modelId)),
                  );
                },
              ),
          ],
        ),
      ],
    );
  }
}
