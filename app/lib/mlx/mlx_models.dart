import 'dart:convert';
import 'dart:io';

/// Canonical public HuggingFace MLX model ids downloaded under `<storage>/models/`.
const mlxQwen35ModelId = 'mlx-community/Qwen3.5-4B-4bit';
const mlxGemma4E2bModelId = 'mlx-community/gemma-4-e2b-it-4bit';
const mlxQwen3AsrModelId = 'mlx-community/Qwen3-ASR-0.6B-4bit';
const mlxQwen3TtsModelId = 'mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit';
const mlxKokoroTtsModelId = 'mlx-community/Kokoro-82M-bf16';
const mlxFlux2KleinModelId = 'mlx-community/FLUX.2-klein-4B-4bit';

const mlxDownloadingSentinel = '.downloading';
const mlxCompleteManifest = '.complete.json';
const mlxCompleteManifestVersion = 2;

/// Local directory for [modelId] under the app-support [root].
Directory mlxModelDirectory(Directory root, String modelId) => Directory(
  [
    root.path,
    'models',
    ...modelId.split('/'),
  ].join(Platform.pathSeparator),
);

/// True only when no transfer is incomplete (`.downloading` absent), every file listed
/// in `.complete.json` (v2 `{path, size, sha256}` or v1 `String` list) exists with
/// valid length, every shard referenced in `model.safetensors.index.json` exists,
/// and at least one config/index + `.safetensors` weight file exist.
bool hasVerifiedMlxModel(Directory? root, String modelId) {
  if (root == null) return false;
  final dir = mlxModelDirectory(root, modelId);
  if (!dir.existsSync()) return false;
  try {
    if (File('${dir.path}${Platform.pathSeparator}$mlxDownloadingSentinel').existsSync()) {
      return false;
    }

    // If model.safetensors.index.json exists, every referenced shard must be present & non-empty.
    final indexFile = File('${dir.path}${Platform.pathSeparator}model.safetensors.index.json');
    if (indexFile.existsSync()) {
      final idx = jsonDecode(indexFile.readAsStringSync());
      if (idx is! Map || idx['weight_map'] is! Map) return false;
      final shards = (idx['weight_map'] as Map).values.whereType<String>().toSet();
      if (shards.isEmpty) return false;
      for (final shard in shards) {
        final sf = File([dir.path, ...shard.split('/')].join(Platform.pathSeparator));
        if (!sf.existsSync() || sf.lengthSync() <= 0) return false;
      }
    }

    final completeFile = File('${dir.path}${Platform.pathSeparator}$mlxCompleteManifest');
    if (completeFile.existsSync()) {
      final decoded = jsonDecode(completeFile.readAsStringSync());
      if (decoded is! Map || decoded['files'] is! List) return false;
      final rawEntries = decoded['files'] as List<Object?>;
      if (rawEntries.isEmpty) return false;
      var hasMeta = false;
      var hasWeights = false;
      for (final entry in rawEntries) {
        String? rel;
        int? expectedSize;
        if (entry is String) {
          rel = entry;
        } else if (entry is Map) {
          rel = entry['path'] as String?;
          expectedSize = (entry['size'] as num?)?.toInt();
        }
        if (rel == null || rel.isEmpty) return false;
        final f = File([dir.path, ...rel.split('/')].join(Platform.pathSeparator));
        if (!f.existsSync()) return false;
        final actualLen = f.lengthSync();
        if (actualLen <= 0) return false;
        if (expectedSize != null && expectedSize > 0 && actualLen != expectedSize) {
          return false;
        }
        final name = rel.split('/').last.toLowerCase();
        if (name == 'config.json' || name == 'model_index.json' || name == 'model.safetensors.index.json') {
          hasMeta = true;
        } else if (name.endsWith('.safetensors')) {
          hasWeights = true;
        }
      }
      return hasMeta && hasWeights;
    }

    // Fallback for pre-seeded / test directories without .complete.json:
    var hasMeta = false;
    var hasWeights = false;
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File || entity.lengthSync() == 0) continue;
      final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last.toLowerCase();
      if (name == 'config.json' || name == 'model_index.json' || name == 'model.safetensors.index.json') {
        hasMeta = true;
      } else if (name.endsWith('.safetensors')) {
        hasWeights = true;
      }
      if (hasMeta && hasWeights) return true;
    }
  } catch (_) {
    return false;
  }
  return false;
}
