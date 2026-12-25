import 'dart:io';

/// Enforces the 1 GB mobile media/image LRU cache cap and downgrades NAS-synced originals
/// older than 30 days into <= 30 KB compact thumbnail placeholders (spec section 7.2).
class MediaLruCache {
  MediaLruCache({
    required this.directory,
    this.maxBytes = 1024 * 1024 * 1024,
    this.downgradeAfter = const Duration(days: 30),
  });

  final Directory directory;
  final int maxBytes;
  final Duration downgradeAfter;

  /// Enforces LRU byte ceiling by evicting oldest modified files first.
  int enforceLruCap() {
    if (!directory.existsSync()) return 0;
    final files = directory.listSync().whereType<File>().toList();
    final stats = <(File, FileStat)>[for (final f in files) (f, f.statSync())]
      ..sort((a, b) => a.$2.modified.compareTo(b.$2.modified));

    var total = stats.fold<int>(0, (sum, e) => sum + e.$2.size);
    var evicted = 0;
    for (final entry in stats) {
      if (total <= maxBytes) break;
      entry.$1.deleteSync();
      total -= entry.$2.size;
      evicted++;
    }
    return evicted;
  }

  /// Downgrades NAS-synced originals older than [downgradeAfter] (30 days) into compact <=30KB thumbnails.
  int downgradeSyncedOriginals(
    Set<String> syncedFileNames, {
    DateTime? now,
    List<int> Function(File original)? makeThumb,
  }) {
    if (!directory.existsSync()) return 0;
    final cutoff = (now ?? DateTime.now()).subtract(downgradeAfter);
    var downgraded = 0;
    for (final file in directory.listSync().whereType<File>()) {
      final name = file.uri.pathSegments.last;
      if (!syncedFileNames.contains(name) || name.endsWith('.thumb.webp')) continue;
      final stat = file.statSync();
      if (stat.modified.isAfter(cutoff)) continue;
      final thumbBytes = makeThumb?.call(file) ?? List<int>.filled(1024, 0);
      final thumbFile = File('${file.path}.thumb.webp');
      thumbFile.writeAsBytesSync(thumbBytes, flush: true);
      file.deleteSync();
      downgraded++;
    }
    return downgraded;
  }
}
