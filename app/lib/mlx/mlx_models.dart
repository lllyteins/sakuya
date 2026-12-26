import 'dart:io';

/// Canonical public HuggingFace MLX model ids downloaded under `<storage>/models/`.
const mlxQwen35ModelId = 'mlx-community/Qwen3.5-4B-4bit';
const mlxGemma4E2bModelId = 'mlx-community/gemma-4-e2b-it-4bit';
const mlxQwen3AsrModelId = 'mlx-community/Qwen3-ASR-0.6B-4bit';
const mlxQwen3TtsModelId = 'mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit';
const mlxKokoroTtsModelId = 'mlx-community/Kokoro-82M-bf16';
const mlxFlux2KleinModelId = 'mlx-community/FLUX.2-klein-4B-4bit';

/// Local directory for [modelId] under the app-support [root].
Directory mlxModelDirectory(Directory root, String modelId) => Directory(
  [
    root.path,
    'models',
    ...modelId.split('/'),
  ].join(Platform.pathSeparator),
);

/// True only when a model config/index (`config.json`, `model_index.json`, or
/// `model.safetensors.index.json`) and at least one non-empty `.safetensors`
/// shard have landed under `<root>/models/<modelId>`.
bool hasVerifiedMlxModel(Directory? root, String modelId) {
  if (root == null) return false;
  final dir = mlxModelDirectory(root, modelId);
  if (!dir.existsSync()) return false;
  var hasMeta = false;
  var hasWeights = false;
  try {
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is! File || entity.lengthSync() == 0) continue;
      final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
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
