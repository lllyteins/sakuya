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

/// Injectable [ModelDownloader] (override in tests).
final modelDownloaderProvider = Provider<ModelDownloader>((ref) => ModelDownloader());

enum FamilyModelDownloadStatus { idle, downloading, paused, done, failed }

/// Controlled error category — never exposes raw exception strings or private URLs to UI.
enum FamilyModelDownloadErrorKind { storage, source }

class FamilyModelDownload {
  const FamilyModelDownload({
    required this.modelId,
    this.status = FamilyModelDownloadStatus.idle,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.sourceLabel,
    this.errorKind,
    this.error,
  });

  final String modelId;
  final FamilyModelDownloadStatus status;
  final int receivedBytes;
  final int totalBytes;
  final String? sourceLabel;
  final FamilyModelDownloadErrorKind? errorKind;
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
  final Set<String> _inFlight = <String>{};
  final Set<String> _pauseRequested = <String>{};
  final Map<String, int> _taskEpochs = <String, int>{};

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
    FamilyModelDownloadErrorKind? errorKind,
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
        errorKind: errorKind,
        error: error,
      ),
    };
  }

  /// Requests pausing an active download, preserving downloaded bytes on disk for resume.
  void pause(String modelId) {
    if (state[modelId]?.status != FamilyModelDownloadStatus.downloading) return;
    _pauseRequested.add(modelId);
    final cur = state[modelId]!;
    _set(
      modelId,
      status: FamilyModelDownloadStatus.paused,
      receivedBytes: cur.receivedBytes,
      totalBytes: cur.totalBytes,
      sourceLabel: cur.sourceLabel,
    );
  }

  /// Auto-resumes ONLY when returning to foreground on Wi-Fi/Ethernet and the same
  /// task is currently paused. Never auto-resumes over cellular or starts concurrent tasks.
  Future<void> resumeOnForeground(String modelId, {required bool isWifiOrEthernet}) async {
    if (!isWifiOrEthernet) return;
    if (_inFlight.contains(modelId)) return;
    if (state[modelId]?.status != FamilyModelDownloadStatus.paused) return;
    await download(modelId);
  }

  Future<void> download(String modelId) async {
    if (_inFlight.contains(modelId) || state[modelId]?.status == FamilyModelDownloadStatus.downloading) {
      return;
    }
    final root = ref.read(familyStorageRootProvider);
    if (root == null) {
      _set(
        modelId,
        status: FamilyModelDownloadStatus.failed,
        errorKind: FamilyModelDownloadErrorKind.storage,
        error: '存储目录不可用，请检查设备空间后重试。',
      );
      return;
    }
    final segments = modelId.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty || segments.any((s) => s == '.' || s == '..')) {
      _set(
        modelId,
        status: FamilyModelDownloadStatus.failed,
        errorKind: FamilyModelDownloadErrorKind.source,
        error: '模型标识无效。',
      );
      return;
    }

    _inFlight.add(modelId);
    _pauseRequested.remove(modelId);
    final taskEpoch = (_taskEpochs[modelId] ?? 0) + 1;
    _taskEpochs[modelId] = taskEpoch;

    final preference = ref.read(modelRegistryPreferenceProvider);
    final nasCfg = ref.read(nasEndpointConfigProvider);
    final hfToken = ref.read(hfBearerTokenProvider);
    final preferChinese = AppLanguageController.initial == AppLanguage.zh ||
        (AppLanguageController.initial == AppLanguage.system &&
            PlatformDispatcher.instance.locale.languageCode == 'zh');
    final downloader = ref.read(modelDownloaderProvider);

    final prev = state[modelId];
    _set(
      modelId,
      status: FamilyModelDownloadStatus.downloading,
      receivedBytes: prev?.receivedBytes ?? 0,
      totalBytes: prev?.totalBytes ?? 0,
      sourceLabel: prev?.sourceLabel,
    );

    var latestReceived = prev?.receivedBytes ?? 0;
    var latestTotal = prev?.totalBytes ?? 0;
    String? latestSource = prev?.sourceLabel;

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
      latestSource = resolved.sourceLabel;

      // Re-verify pinned Gemma artifact before downloading.
      final filesToFetch = modelId == mlxGemma4E2bModelId
          ? filterPinnedGemmaFiles(resolved.files)
          : resolved.files;
      if (filesToFetch.isEmpty) {
        throw StateError('source_artifact_mismatch');
      }
      if (modelId == mlxGemma4E2bModelId &&
          resolved.revision != null &&
          resolved.revision != kPinnedGemma4E2bArtifact.revision) {
        throw StateError('source_revision_mismatch');
      }

      final modelDir = mlxModelDirectory(root, modelId);
      await modelDir.create(recursive: true);
      final sentinel = File('${modelDir.path}${Platform.pathSeparator}$mlxDownloadingSentinel');
      final completeFile = File('${modelDir.path}${Platform.pathSeparator}$mlxCompleteManifest');
      if (await completeFile.exists()) await completeFile.delete();
      await sentinel.writeAsString(modelId, flush: true);

      final totalBytes = filesToFetch.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
      latestTotal = totalBytes;
      var completedBytes = 0;

      final manifestEntries = <Map<String, Object?>>[];
      for (final file in filesToFetch) {
        final relSegments = file.relativePath.split('/');
        final target = File([modelDir.path, ...relSegments].join(Platform.pathSeparator));
        var lastEmit = 0;
        final saved = await downloader.downloadVerified(
          url: file.downloadUrl,
          targetFile: target,
          expectedSha256: file.expectedSha256,
          expectedBytes: file.sizeBytes > 0 ? file.sizeBytes : null,
          bearerToken: file.bearerToken,
          shouldContinue: () =>
              ref.mounted && !_pauseRequested.contains(modelId) && _taskEpochs[modelId] == taskEpoch,
          onProgress: (received, _) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final overall = completedBytes + received;
            latestReceived = overall;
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
        latestReceived = completedBytes;
        _set(
          modelId,
          status: FamilyModelDownloadStatus.downloading,
          receivedBytes: completedBytes,
          totalBytes: totalBytes,
          sourceLabel: resolved.sourceLabel,
        );
      }

      final manifestPayload = <String, Object?>{
        'version': mlxCompleteManifestVersion,
        'model_id': modelId,
        if (modelId == mlxGemma4E2bModelId)
          'revision': kPinnedGemma4E2bArtifact.revision
        else if (resolved.revision != null)
          'revision': resolved.revision,
        'source': resolved.sourceLabel,
        'files': manifestEntries,
      };
      final tmpComplete = File('${completeFile.path}.tmp');
      await tmpComplete.writeAsString(jsonEncode(manifestPayload), flush: true);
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
    } on ResumableDownloadException catch (e) {
      latestReceived = e.receivedBytes;
      if (e.expectedBytes > 0) latestTotal = e.expectedBytes;
      _set(
        modelId,
        status: FamilyModelDownloadStatus.paused,
        receivedBytes: latestReceived,
        totalBytes: latestTotal,
        sourceLabel: latestSource,
      );
      _invalidateModelReady(modelId);
    } on FileSystemException {
      _set(
        modelId,
        status: FamilyModelDownloadStatus.failed,
        receivedBytes: latestReceived,
        totalBytes: latestTotal,
        sourceLabel: latestSource,
        errorKind: FamilyModelDownloadErrorKind.storage,
        error: '写入本地存储失败，请检查剩余空间后重试。',
      );
      _invalidateModelReady(modelId);
    } catch (error) {
      final isStorage = error is StateError && error.message.startsWith('storage_');
      final isNetworkInterrupt = error is SocketException || error is TimeoutException;
      if (isNetworkInterrupt) {
        _set(
          modelId,
          status: FamilyModelDownloadStatus.paused,
          receivedBytes: latestReceived,
          totalBytes: latestTotal,
          sourceLabel: latestSource,
          errorKind: FamilyModelDownloadErrorKind.source,
          error: '网络中断，已保留进度，可点击继续下载。',
        );
      } else {
        _set(
          modelId,
          status: FamilyModelDownloadStatus.failed,
          receivedBytes: latestReceived,
          totalBytes: latestTotal,
          sourceLabel: latestSource,
          errorKind: isStorage ? FamilyModelDownloadErrorKind.storage : FamilyModelDownloadErrorKind.source,
          error: isStorage
              ? '本地存储校验失败，请检查剩余空间后重试。'
              : '模型来源或文件校验未通过，请稍后重试或切换镜像源。',
        );
      }
      _invalidateModelReady(modelId);
    } finally {
      _inFlight.remove(modelId);
    }
  }

  /// Evicts any active brain slot backed by [modelId] FIRST before deleting files on disk.
  Future<void> deleteLocalModel(String modelId) async {
    if (_inFlight.contains(modelId) || state[modelId]?.status == FamilyModelDownloadStatus.downloading) {
      return;
    }
    final root = ref.read(familyStorageRootProvider);
    if (root == null) return;
    final targetSlot = modelId == familyGemma4ModelId ? mlxGemma4E2bSlot : null;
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
    if (modelId == familyGemma4ModelId) {
      ref.invalidate(familyGemma4ModelReadyProvider);
    }
    if (modelId == familyQwen35ModelId) {
      ref.invalidate(familyQwen35ModelReadyProvider);
    }
  }
}
