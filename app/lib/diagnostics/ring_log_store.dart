import 'dart:io';

/// 2 x 5 MB ring-buffered diagnostic log store (spec section 7.2).
/// Masks API keys, Bearer tokens, and cookies at ingress; never exceeds 2 files x maxFileBytes.
class RingLogStore {
  RingLogStore({
    required this.directory,
    this.maxFileBytes = 5 * 1024 * 1024,
  });

  final Directory directory;
  final int maxFileBytes;

  static final _secretRe = RegExp(
    r'(sk-[A-Za-z0-9_-]{8,}|Bearer\s+[A-Za-z0-9._-]{8,}|api[_-]?key[=:]\s*[^\s,;]+|cookie[=:]\s*[^\s;]+)',
    caseSensitive: false,
  );

  File get _current => File('${directory.path}/familypocket.0.log');
  File get _archive => File('${directory.path}/familypocket.1.log');

  static String sanitize(String line) => line.replaceAll(_secretRe, '[REDACTED]');

  void append(String category, String message, {DateTime? now}) {
    directory.createSync(recursive: true);
    final ts = (now ?? DateTime.now()).toUtc().toIso8601String();
    final entry = '$ts [$category] ${sanitize(message)}\n';

    if (_current.existsSync() && _current.lengthSync() + entry.length > maxFileBytes) {
      if (_archive.existsSync()) {
        _archive.deleteSync();
      }
      _current.renameSync(_archive.path);
    }
    _current.writeAsStringSync(entry, mode: FileMode.append, flush: true);
  }

  int totalBytes() {
    var sum = 0;
    if (_current.existsSync()) sum += _current.lengthSync();
    if (_archive.existsSync()) sum += _archive.lengthSync();
    return sum;
  }
}
