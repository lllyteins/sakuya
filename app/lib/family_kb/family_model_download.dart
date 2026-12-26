import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../mlx/mlx_channel.dart';
import '../mlx/mlx_models.dart';
import '../mlx/mlx_slot_arbiter.dart';
import '../mlx/model_downloader.dart';
import '../mlx/model_registry.dart';
import '../secrets/secure_storage.dart';
import '../state/locale_state.dart';
import 'family_providers.dart';

const _registryPrefKey = 'family_model_registry_pref';
const _hfTokenKey = 'family_hf_bearer_token';

/// User-selected 3-tier model download source (defaults to [ModelRegistryPreference.auto]).
final modelRegistryPreferenceProvider =
    NotifierProvider<ModelRegistryPreferenceController, ModelRegistryPreference>(
  ModelRegistryPreferenceController.new,
);

class ModelRegistryPreferenceController extends Notifier<ModelRegistryPreference> {
  @override
  ModelRegistryPreference build() {
    unawaited(_load());
    return ModelRegistryPreference.auto;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_registryPrefKey);
      if (ref.mounted && stored != null) {
        state = ModelRegistryPreference.parse(stored);
      }
    } catch (_) {}
  }

  Future<void> setPreference(ModelRegistryPreference pref) async {
    state = pref;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_registryPrefKey, pref.name);
    } catch (_) {}
  }
}

/// Optional HuggingFace Bearer token stored in [AppSecureStorage] for gated repos.
final hfBearerTokenProvider = NotifierProvider<HfBearerTokenController, String>(
  HfBearerTokenController.new,
);

class HfBearerTokenController extends Notifier<String> {
  static const _secure = AppSecureStorage();

  @override
  String build() {
    unawaited(_load());
    return '';
  }

  Future<void> _load() async {
    try {
      final tok = await _secure.read(key: _hfTokenKey);
      if (ref.mounted && tok != null) state = tok.trim();
    } catch (_) {}
  }

  Future<void> save(String token) async {
    final clean = token.trim();
    state = clean;
    try {
      if (clean.isEmpty) {
        await _secure.delete(key: _hfTokenKey);
      } else {
        await _secure.write(key: _hfTokenKey, value: clean);
      }
    } catch (_) {}
  }
}

/// Injectable [ModelSourceResolver] (override in tests to mock HF / NAS endpoints).
final modelSourceResolverProvider = Provider<ModelSourceResolver>((ref) {
  final resolver = ModelSourceResolver();
  ref.onDispose(resolver.close);
  return resolver;
});

enum FamilyModelDownloadStatus { idle, downloading, done, failed }

class FamilyModelDownload {
  const FamilyModelDownload({
    required this.modelId,
    this.status = FamilyModelDownloadStatus.idle,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.sourceLabel,
    this.error,
  });

  final String modelId;
  final FamilyModelDownloadStatus status;
  final int receivedBytes;
  final int totalBytes;
  final String? sourceLabel;
  final String? error;

  double? get fraction => totalBytes <= 0 ? null : (receivedBytes / totalBytes).clamp(0.0, 1.0);
}

/// Downloads a model directory via 3-tier [ModelSourceResolver] (Paired NAS ->
/// `hf-mirror.com` -> `huggingface.co`) using resumable [ModelDownloader] transfers.
final familyModelDownloadProvider =
    NotifierProvider<FamilyModelDownloadController, Map<String, FamilyModelDownload>>(
  FamilyModelDownloadController.new,
);

class FamilyModelDownloadController extends Notifier<Map<String, FamilyModelDownload>> {
  final ModelDownloader _downloader = ModelDownloader();

  @override
  Map<String, FamilyModelDownload> build() => const {};

  FamilyModelDownload statusOf(String modelId) =>
      state[modelId] ?? FamilyModelDownload(modelId: modelId);

  void _set(
    String modelId, {
    required FamilyModelDownloadStatus status,
    int receivedBytes = 0,
    int totalBytes = 0,
    String? sourceLabel,
    String? error,
  }) {
    if (!ref.mounted) return;
    state = {
      ...state,
      modelId: FamilyModelDownload(
        modelId: modelId,
        status: status,
        receivedBytes: receivedBytes,
        totalBytes: totalBytes,
        sourceLabel: sourceLabel,
        error: error,
      ),
    };
  }

  Future<void> download(String modelId) async {
    if (state[modelId]?.status == FamilyModelDownloadStatus.downloading) return;
    final root = ref.read(familyStorageRootProvider);
    if (root == null) {
      _set(modelId, status: FamilyModelDownloadStatus.failed, error: '存储目录不可用');
      return;
    }
    final segments = modelId.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty || segments.any((s) => s == '.' || s == '..')) {
      _set(modelId, status: FamilyModelDownloadStatus.failed, error: '模型 ID 无效');
      return;
    }

    final preference = ref.read(modelRegistryPreferenceProvider);
    final nasCfg = ref.read(nasEndpointConfigProvider);
    final hfToken = ref.read(hfBearerTokenProvider);
    final preferChinese = AppLanguageController.initial == AppLanguage.zh ||
        (AppLanguageController.initial == AppLanguage.system &&
            PlatformDispatcher.instance.locale.languageCode == 'zh');

    _set(modelId, status: FamilyModelDownloadStatus.downloading);
    try {
      final resolved = await ref.read(modelSourceResolverProvider).resolve(
            modelId: modelId,
            preference: preference,
            preferChineseMirror: preferChinese,
            nasPaired: isNasPaired(nasCfg),
            resolveNasBase: () => ref.read(endpointResolverProvider).resolve(),
            nasBearerToken: nasCfg.bearerToken,
            hfBearerToken: hfToken,
          );

      final modelDir = mlxModelDirectory(root, modelId);
      await modelDir.create(recursive: true);
      final sentinel = File('${modelDir.path}${Platform.pathSeparator}$mlxDownloadingSentinel');
      final completeFile = File('${modelDir.path}${Platform.pathSeparator}$mlxCompleteManifest');
      if (await completeFile.exists()) await completeFile.delete();
      await sentinel.writeAsString(modelId, flush: true);

      final totalBytes = resolved.files.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
      var completedBytes = 0;

      final manifestEntries = <Map<String, Object?>>[];
      for (final file in resolved.files) {
        final relSegments = file.relativePath.split('/');
        final target = File([modelDir.path, ...relSegments].join(Platform.pathSeparator));
        var lastEmit = 0;
        final saved = await _downloader.downloadVerified(
          url: file.downloadUrl,
          targetFile: target,
          expectedSha256: file.expectedSha256,
          expectedBytes: file.sizeBytes > 0 ? file.sizeBytes : null,
          bearerToken: file.bearerToken,
          onProgress: (received, _) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final overall = completedBytes + received;
            if (lastEmit != 0 && now - lastEmit < 150 && overall < totalBytes) return;
            lastEmit = now;
            _set(
              modelId,
              status: FamilyModelDownloadStatus.downloading,
              receivedBytes: overall,
              totalBytes: totalBytes,
              sourceLabel: resolved.sourceLabel,
            );
          },
        );
        final actualSize = await saved.length();
        manifestEntries.add({
          'path': file.relativePath,
          'size': actualSize,
          if (file.expectedSha256 != null) 'sha256': file.expectedSha256,
        });
        completedBytes += file.sizeBytes > 0 ? file.sizeBytes : actualSize;
        _set(
          modelId,
          status: FamilyModelDownloadStatus.downloading,
          receivedBytes: completedBytes,
          totalBytes: totalBytes,
          sourceLabel: resolved.sourceLabel,
        );
      }

      final tmpComplete = File('${completeFile.path}.tmp');
      await tmpComplete.writeAsString(
        jsonEncode({
          'version': mlxCompleteManifestVersion,
          'model_id': modelId,
          'source': resolved.sourceLabel,
          'files': manifestEntries,
        }),
        flush: true,
      );
      await tmpComplete.rename(completeFile.path);
      if (await sentinel.exists()) await sentinel.delete();

      _set(
        modelId,
        status: FamilyModelDownloadStatus.done,
        receivedBytes: completedBytes,
        totalBytes: totalBytes,
        sourceLabel: resolved.sourceLabel,
      );
      _invalidateModelReady(modelId);
      try {
        ref.read(mlxSlotArbiterProvider.notifier).clearFailureForModel(modelId);
        unawaited(ref.read(mlxSlotArbiterProvider.notifier).reconcile());
      } catch (_) {}
    } catch (error) {
      _set(modelId, status: FamilyModelDownloadStatus.failed, error: '$error');
      _invalidateModelReady(modelId);
    }
  }

  /// Evicts any active MLX brain slot backed by [modelId] FIRST so mmap-ed
  /// `.safetensors` buffers are released before unlinking files on disk.
  Future<void> deleteLocalModel(String modelId) async {
    if (state[modelId]?.status == FamilyModelDownloadStatus.downloading) return;
    final root = ref.read(familyStorageRootProvider);
    if (root == null) return;
    final targetSlot = modelId == familyQwen35ModelId
        ? 'qwen35_4b'
        : modelId == familyGemma4ModelId
            ? 'gemma4_e2b'
            : null;
    if (targetSlot != null) {
      try {
        final status = await MlxChannel.getStatus();
        if (status?.activeBrainSlot == targetSlot) {
          await MlxChannel.switchBrainSlot(slot: 'none');
        }
      } catch (_) {}
    }
    final dir = mlxModelDirectory(root, modelId);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    if (ref.mounted) {
      final next = Map<String, FamilyModelDownload>.from(state)..remove(modelId);
      state = next;
    }
    _invalidateModelReady(modelId);
    try {
      await ref.read(mlxSlotArbiterProvider.notifier).reconcile();
    } catch (_) {}
  }

  void _invalidateModelReady(String modelId) {
    if (!ref.mounted) return;
    if (modelId == familyQwen35ModelId) {
      ref.invalidate(familyQwen35ModelReadyProvider);
    }
    if (modelId == familyGemma4ModelId) {
      ref.invalidate(familyGemma4ModelReadyProvider);
    }
  }
}
