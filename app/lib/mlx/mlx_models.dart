import 'dart:convert';
import 'dart:io';

/// Canonical on-device Gemma 4 E2B LiteRT-LM artifact (Issue #11 R5 §3).
/// `mlxGemma4E2bModelId` is the download repository; `mlxGemma4E2bSlot` is the
/// local slot & request model name — never swap the two.
const mlxGemma4E2bModelId = 'litert-community/gemma-4-E2B-it-litert-lm';
const mlxGemma4E2bSlot = 'gemma4_e2b';
const mlxGemma4E2bRevision = 'c6a1202a829ddd234650c1adaebfa7215c935c8b';
const mlxGemma4E2bFileName = 'gemma-4-E2B-it.litertlm';
const mlxGemma4E2bFileSize = 2481831936;
const mlxGemma4E2bFileSha256 = '3bbd6af6e175fec302cf1a0ebbbf13a0dd15a446215e20abec980042d9f27415';

/// Legacy model IDs kept only as constants for migration/test compatibility.
const mlxQwen35ModelId = 'mlx-community/Qwen3.5-4B-4bit';
const mlxQwen3AsrModelId = 'mlx-community/Qwen3-ASR-0.6B-4bit';
const mlxQwen3TtsModelId = 'mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit';
const mlxKokoroTtsModelId = 'mlx-community/Kokoro-82M-bf16';
const mlxFlux2KleinModelId = 'mlx-community/FLUX.2-klein-4B-4bit';

const mlxDownloadingSentinel = '.downloading';
const mlxCompleteManifest = '.complete.json';
const mlxCompleteManifestVersion = 2;

/// Pinned single-file descriptor for Gemma 4 E2B.
class PinnedModelArtifact {
  const PinnedModelArtifact({
    required this.modelId,
    required this.revision,
    required this.filePath,
    required this.sizeBytes,
    required this.sha256,
  });

  final String modelId;
  final String revision;
  final String filePath;
  final int sizeBytes;
  final String sha256;
}

const kPinnedGemma4E2bArtifact = PinnedModelArtifact(
  modelId: mlxGemma4E2bModelId,
  revision: mlxGemma4E2bRevision,
  filePath: mlxGemma4E2bFileName,
  sizeBytes: mlxGemma4E2bFileSize,
  sha256: mlxGemma4E2bFileSha256,
);

/// Local directory for [modelId] under the app-support [root].
Directory mlxModelDirectory(Directory root, String modelId) => Directory(
  [
    root.path,
    'models',
    ...modelId.split('/'),
  ].join(Platform.pathSeparator),
);

/// True only when no transfer is incomplete (`.downloading` absent) and the
/// artifact on disk matches the strict verification rules.
///
/// For [mlxGemma4E2bModelId], requires v2 `.complete.json` with exact pinned
/// `model_id`, `revision`, single file `path`/`size`/`sha256`, regular file type
/// (not symlink/directory), and exact byte length. Manifest-less legacy
/// safetensors fallbacks are strictly forbidden for Gemma 4 E2B.
bool hasVerifiedMlxModel(Directory? root, String modelId) {
  if (root == null) return false;
  final dir = mlxModelDirectory(root, modelId);
  if (!dir.existsSync()) return false;
  try {
    if (File('${dir.path}${Platform.pathSeparator}$mlxDownloadingSentinel').existsSync()) {
      return false;
    }

    if (modelId == mlxGemma4E2bModelId) {
      return _hasVerifiedPinnedGemma(dir);
    }

    // Legacy multi-file safetensors verification (non-Gemma models only).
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

bool _hasVerifiedPinnedGemma(Directory dir) {
  final completePath = '${dir.path}${Platform.pathSeparator}$mlxCompleteManifest';
  if (FileSystemEntity.typeSync(completePath, followLinks: false) != FileSystemEntityType.file) {
    return false;
  }
  final decoded = jsonDecode(File(completePath).readAsStringSync());
  if (decoded is! Map) return false;
  if ((decoded['version'] as num?)?.toInt() != mlxCompleteManifestVersion) return false;
  if (decoded['model_id'] != kPinnedGemma4E2bArtifact.modelId) return false;
  if (decoded['revision'] != kPinnedGemma4E2bArtifact.revision) return false;
  final files = decoded['files'];
  if (files is! List || files.length != 1) return false;
  final entry = files.single;
  if (entry is! Map) return false;
  if (entry['path'] != kPinnedGemma4E2bArtifact.filePath) return false;
  if ((entry['size'] as num?)?.toInt() != kPinnedGemma4E2bArtifact.sizeBytes) return false;
  final sha = (entry['sha256'] as String?)?.trim().toLowerCase();
  if (sha != kPinnedGemma4E2bArtifact.sha256) return false;

  final weightPath = '${dir.path}${Platform.pathSeparator}${kPinnedGemma4E2bArtifact.filePath}';
  if (FileSystemEntity.typeSync(weightPath, followLinks: false) != FileSystemEntityType.file) {
    return false;
  }
  final stat = File(weightPath).statSync();
  return stat.type == FileSystemEntityType.file && stat.size == kPinnedGemma4E2bArtifact.sizeBytes;
}
