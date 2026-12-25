import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../mlx/model_downloader.dart';
import 'family_providers.dart';

enum FamilyModelDownloadStatus { idle, downloading, done, failed }

class FamilyModelDownload {
  const FamilyModelDownload({
    required this.modelId,
    this.status = FamilyModelDownloadStatus.idle,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.error,
  });

  final String modelId;
  final FamilyModelDownloadStatus status;
  final int receivedBytes;
  final int totalBytes;
  final String? error;

  double? get fraction => totalBytes <= 0 ? null : (receivedBytes / totalBytes).clamp(0.0, 1.0);
}

/// Downloads a model directory from the NAS `/family/v1/static/models/` static
/// endpoint using resumable, SHA-256 verified [ModelDownloader] transfers.
final familyModelDownloadProvider =
    NotifierProvider<FamilyModelDownloadController, Map<String, FamilyModelDownload>>(
  FamilyModelDownloadController.new,
);

class FamilyModelDownloadController extends Notifier<Map<String, FamilyModelDownload>> {
  final ModelDownloader _downloader = ModelDownloader();
  final http.Client _http = http.Client();

  @override
  Map<String, FamilyModelDownload> build() {
    ref.onDispose(_http.close);
    return const {};
  }

  FamilyModelDownload statusOf(String modelId) =>
      state[modelId] ?? FamilyModelDownload(modelId: modelId);

  void _set(
    String modelId, {
    required FamilyModelDownloadStatus status,
    int receivedBytes = 0,
    int totalBytes = 0,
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
    final base = await ref.read(endpointResolverProvider).resolve();
    if (base == null) {
      _set(modelId, status: FamilyModelDownloadStatus.failed, error: '未找到可用的 NAS 地址');
      return;
    }
    final token = ref.read(nasEndpointConfigProvider).bearerToken;
    final encodedModel = segments.map(Uri.encodeComponent).join('/');
    final manifestUrl = base.resolve('/family/v1/static/models/$encodedModel/manifest.json');
    _set(modelId, status: FamilyModelDownloadStatus.downloading);
    try {
      final resp = await _http.get(manifestUrl, headers: {
        if (token.isNotEmpty) 'Authorization': 'Bearer $token',
      });
      if (resp.statusCode != 200) {
        throw HttpException('manifest HTTP ${resp.statusCode}', uri: manifestUrl);
      }
      final manifest = jsonDecode(utf8.decode(resp.bodyBytes));
      if (manifest is! Map) throw const FormatException('invalid model manifest');
      final files = (manifest['files'] as List<Object?>? ?? const [])
          .whereType<Map>()
          .map((entry) => Map<String, Object?>.from(entry))
          .toList();
      if (files.isEmpty) throw const FormatException('model manifest has no files');

      final modelDir = Directory([root.path, 'models', ...segments].join(Platform.pathSeparator));
      await modelDir.create(recursive: true);
      final totalBytes = files.fold<int>(
        0,
        (sum, entry) => sum + ((entry['size'] as num?)?.toInt() ?? 0),
      );
      var completedBytes = 0;
      for (final entry in files) {
        final rawName = entry['name'];
        final sha = (entry['sha256'] as String?)?.trim().toLowerCase() ?? '';
        if (rawName is! String || rawName.isEmpty || sha.length != 64) {
          throw const FormatException('invalid manifest file entry');
        }
        final relSegments = rawName.split('/');
        if (relSegments.any((s) => s.isEmpty || s == '.' || s == '..')) {
          throw const FormatException('unsafe manifest file path');
        }
        final target = File([modelDir.path, ...relSegments].join(Platform.pathSeparator));
        final encodedName = relSegments.map(Uri.encodeComponent).join('/');
        final url = base.resolve('/family/v1/static/models/$encodedModel/$encodedName');
        final declaredSize = (entry['size'] as num?)?.toInt() ?? 0;
        var lastEmit = 0;
        await _downloader.downloadVerified(
          url: url,
          targetFile: target,
          expectedSha256: sha,
          bearerToken: token,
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
            );
          },
        );
        completedBytes += declaredSize;
        _set(
          modelId,
          status: FamilyModelDownloadStatus.downloading,
          receivedBytes: completedBytes,
          totalBytes: totalBytes,
        );
      }
      _set(
        modelId,
        status: FamilyModelDownloadStatus.done,
        receivedBytes: completedBytes,
        totalBytes: totalBytes,
      );
      if (modelId == familyQwen35ModelId) {
        ref.invalidate(familyQwen35ModelReadyProvider);
      }
      if (modelId == familyGemma4ModelId) {
        ref.invalidate(familyGemma4ModelReadyProvider);
      }
    } catch (error) {
      _set(modelId, status: FamilyModelDownloadStatus.failed, error: '$error');
    }
  }
}
