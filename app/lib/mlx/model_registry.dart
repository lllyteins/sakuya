import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Allowed runtime extensions when downloading from HuggingFace / `hf-mirror.com`.
/// Skips `README.md`, `samples/*.wav`, and duplicate PyTorch `voices/*.pt` files.
const kAllowedModelFileExtensions = <String>{
  '.json',
  '.jinja',
  '.txt',
  '.tiktoken',
  '.model',
  '.safetensors',
  '.spm',
};

/// 3-tier model download source preference (Architecture v3.0 Pillar A).
enum ModelRegistryPreference {
  auto, // 1. Paired NAS (if configured & HTTP 200) -> 2. hf-mirror.com -> 3. huggingface.co
  hfMirror, // https://hf-mirror.com only
  huggingFace, // https://huggingface.co only
  nasOnly; // Paired NAS only

  static ModelRegistryPreference parse(String? raw) => ModelRegistryPreference.values.firstWhere(
    (v) => v.name == raw,
    orElse: () => ModelRegistryPreference.auto,
  );
}

class RemoteModelFile {
  const RemoteModelFile({
    required this.relativePath,
    required this.downloadUrl,
    required this.sizeBytes,
    this.expectedSha256,
    this.bearerToken,
  });

  final String relativePath;
  final Uri downloadUrl;
  final int sizeBytes;

  /// 64-hex SHA-256 for NAS files & HF LFS blobs; null for HF non-LFS text/JSON files.
  final String? expectedSha256;
  final String? bearerToken;
}

class ResolvedModelManifest {
  const ResolvedModelManifest({
    required this.sourceLabel,
    required this.files,
  });

  final String sourceLabel;
  final List<RemoteModelFile> files;
}

/// Parses a NAS `/family/v1/static/models/<id>/manifest.json` response into [RemoteModelFile] entries.
List<RemoteModelFile> parseNasManifestFiles({
  required Uri nasBase,
  required String encodedModel,
  required Map<String, Object?> manifest,
  String? bearerToken,
}) {
  final rawFiles = (manifest['files'] as List<Object?>? ?? const []).whereType<Map>();
  final out = <RemoteModelFile>[];
  for (final entry in rawFiles) {
    final rawName = entry['name'];
    final sha = (entry['sha256'] as String?)?.trim().toLowerCase() ?? '';
    if (rawName is! String || rawName.isEmpty || sha.length != 64) {
      throw const FormatException('invalid manifest file entry');
    }
    final relSegments = rawName.split('/');
    if (relSegments.any((s) => s.isEmpty || s == '.' || s == '..')) {
      throw const FormatException('unsafe manifest file path');
    }
    final encodedName = relSegments.map(Uri.encodeComponent).join('/');
    out.add(
      RemoteModelFile(
        relativePath: rawName,
        downloadUrl: nasBase.resolve('/family/v1/static/models/$encodedModel/$encodedName'),
        sizeBytes: (entry['size'] as num?)?.toInt() ?? 0,
        expectedSha256: sha,
        bearerToken: bearerToken,
      ),
    );
  }
  return out;
}

/// Parses a HuggingFace `/api/models/<repoId>?blobs=true` JSON response into filtered
/// [RemoteModelFile] entries pinned to the snapshot commit `sha`.
List<RemoteModelFile> parseHuggingFaceModelFiles({
  required Uri hubBase,
  required String repoId,
  required Map<String, Object?> data,
  String? bearerToken,
}) {
  final commitSha = (data['sha'] as String?)?.trim();
  final revision = (commitSha != null && commitSha.isNotEmpty) ? commitSha : 'main';
  final repoSegments = repoId.split('/').where((s) => s.isNotEmpty).map(Uri.encodeComponent).join('/');
  final siblings = (data['siblings'] as List<Object?>? ?? const []).whereType<Map>();

  final files = <RemoteModelFile>[];
  var hasMeta = false;
  var hasWeights = false;
  for (final sib in siblings) {
    final rfilename = sib['rfilename'];
    if (rfilename is! String || rfilename.isEmpty) continue;
    if (rfilename.startsWith('.') || rfilename.startsWith('samples/') || rfilename.contains('..')) {
      continue;
    }
    final segments = rfilename.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..' || s.startsWith('.'))) {
      continue;
    }
    final lower = rfilename.toLowerCase();
    final allowed = kAllowedModelFileExtensions.any(lower.endsWith);
    if (!allowed) continue;

    final fileName = segments.last.toLowerCase();
    if (fileName == 'config.json' || fileName == 'model_index.json' || fileName == 'model.safetensors.index.json') {
      hasMeta = true;
    } else if (fileName.endsWith('.safetensors')) {
      hasWeights = true;
    }

    final lfs = sib['lfs'];
    String? sha256Hex;
    var sizeBytes = (sib['size'] as num?)?.toInt() ?? 0;
    if (lfs is Map) {
      final lfsSha = (lfs['sha256'] as String?)?.trim().toLowerCase();
      if (lfsSha != null && lfsSha.length == 64) {
        sha256Hex = lfsSha;
      }
      final lfsSize = (lfs['size'] as num?)?.toInt();
      if (lfsSize != null && lfsSize > 0) {
        sizeBytes = lfsSize;
      }
    }

    final encodedPath = segments.map(Uri.encodeComponent).join('/');
    files.add(
      RemoteModelFile(
        relativePath: rfilename,
        downloadUrl: hubBase.resolve('/$repoSegments/resolve/$revision/$encodedPath'),
        sizeBytes: sizeBytes,
        expectedSha256: sha256Hex,
        bearerToken: (bearerToken != null && bearerToken.isNotEmpty) ? bearerToken : null,
      ),
    );
  }
  if (!hasMeta || !hasWeights) {
    return const [];
  }
  return files;
}

/// Resolves a model's file manifest across Paired NAS (optional) and Public Cloud
/// (`hf-mirror.com` <-> `huggingface.co`) according to [ModelRegistryPreference].
class ModelSourceResolver {
  ModelSourceResolver({
    http.Client? client,
    this.hfMirrorBase = 'https://hf-mirror.com',
    this.huggingFaceBase = 'https://huggingface.co',
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  final http.Client _client;
  final bool _ownsClient;
  final String hfMirrorBase;
  final String huggingFaceBase;

  void close() {
    if (_ownsClient) _client.close();
  }

  Future<ResolvedModelManifest> resolve({
    required String modelId,
    required ModelRegistryPreference preference,
    required bool preferChineseMirror,
    bool nasPaired = false,
    Future<Uri?> Function()? resolveNasBase,
    String nasBearerToken = '',
    String hfBearerToken = '',
  }) async {
    final segments = modelId.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty || segments.any((s) => s == '.' || s == '..')) {
      throw const FormatException('模型 ID 无效');
    }
    final encodedModel = segments.map(Uri.encodeComponent).join('/');

    // Tier 1: Paired NAS (LAN Gigabit speed) when auto or nasOnly.
    if (preference == ModelRegistryPreference.auto || preference == ModelRegistryPreference.nasOnly) {
      if (nasPaired && resolveNasBase != null) {
        try {
          final base = await resolveNasBase();
          if (base != null) {
            final manifestUrl = base.resolve('/family/v1/static/models/$encodedModel/manifest.json');
            final resp = await _client
                .get(
                  manifestUrl,
                  headers: {if (nasBearerToken.isNotEmpty) 'Authorization': 'Bearer $nasBearerToken'},
                )
                .timeout(const Duration(seconds: 4));
            if (resp.statusCode == HttpStatus.ok) {
              final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
              if (decoded is Map) {
                final files = parseNasManifestFiles(
                  nasBase: base,
                  encodedModel: encodedModel,
                  manifest: Map<String, Object?>.from(decoded),
                  bearerToken: nasBearerToken,
                );
                if (files.isNotEmpty) {
                  return ResolvedModelManifest(sourceLabel: 'NAS', files: files);
                }
              }
            }
          }
        } catch (_) {
          // Fall through to public cloud mirrors in auto mode.
        }
      }
      if (preference == ModelRegistryPreference.nasOnly) {
        throw StateError('当前设为仅从 NAS 下载，请先配对 NAS 或切换为公开云镜像源');
      }
    }

    // Tier 2 & 3: Public cloud registries (hf-mirror.com <-> huggingface.co).
    final candidates = switch (preference) {
      ModelRegistryPreference.hfMirror => [hfMirrorBase],
      ModelRegistryPreference.huggingFace => [huggingFaceBase],
      ModelRegistryPreference.auto =>
        preferChineseMirror ? [hfMirrorBase, huggingFaceBase] : [huggingFaceBase, hfMirrorBase],
      ModelRegistryPreference.nasOnly => const <String>[],
    };

    Object? lastError;
    for (final rawHub in candidates) {
      final hubBase = Uri.parse(rawHub);
      final apiUrl = hubBase.resolve('/api/models/$encodedModel?blobs=true');
      try {
        final resp = await _client
            .get(
              apiUrl,
              headers: {if (hfBearerToken.isNotEmpty) 'Authorization': 'Bearer $hfBearerToken'},
            )
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode != HttpStatus.ok) {
          lastError = HttpException('HTTP ${resp.statusCode}', uri: apiUrl);
          continue;
        }
        final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
        if (decoded is! Map) {
          lastError = const FormatException('invalid HuggingFace model response');
          continue;
        }
        final files = parseHuggingFaceModelFiles(
          hubBase: hubBase,
          repoId: modelId,
          data: Map<String, Object?>.from(decoded),
          bearerToken: hfBearerToken,
        );
        if (files.isEmpty) {
          lastError = const FormatException('model repository missing config or safetensors');
          continue;
        }
        return ResolvedModelManifest(sourceLabel: hubBase.host, files: files);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('无法从公开云镜像获取 $modelId 清单: $lastError');
  }
}
