import 'dart:io';

/// Canonical on-disk model ids downloaded under `<storage>/models/`.
const mlxQwen35ModelId = 'mlx-community/Qwen3.5-4B-4bit';
const mlxGemma4E2bModelId = 'mlx-community/gemma-4-e2b-it-4bit';

/// Local directory for [modelId] under the app-support [root].
Directory mlxModelDirectory(Directory root, String modelId) => Directory(
  [
    root.path,
    'models',
    ...modelId.split('/'),
  ].join(Platform.pathSeparator),
);

/// True only when config.json and at least one non-empty safetensors shard have
/// landed under `<root>/models/<modelId>`.
bool hasVerifiedMlxModel(Directory? root, String modelId) {
  if (root == null) return false;
  final dir = mlxModelDirectory(root, modelId);
  if (!dir.existsSync()) return false;
  final config = File('${dir.path}${Platform.pathSeparator}config.json');
  if (!config.existsSync() || config.lengthSync() == 0) return false;
  try {
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is File &&
          entity.path.endsWith('.safetensors') &&
          entity.lengthSync() > 0) {
        return true;
      }
    }
  } catch (_) {
    return false;
  }
  return false;
}
