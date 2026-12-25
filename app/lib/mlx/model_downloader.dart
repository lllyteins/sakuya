import 'dart:io';

import 'package:crypto/crypto.dart';

/// Resumable HTTP Range downloader for NAS static models & `.voicepack` assets.
/// Downloads into `<target>.tmp`, verifies SHA-256, and atomically renames into place.
class ModelDownloader {
  ModelDownloader({HttpClient? client}) : _client = client ?? HttpClient();

  final HttpClient _client;

  Future<File> downloadVerified({
    required Uri url,
    required File targetFile,
    required String expectedSha256,
    String? bearerToken,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    if (await targetFile.exists()) {
      final existing = await _sha256File(targetFile);
      if (existing == expectedSha256.toLowerCase()) {
        return targetFile;
      }
    }

    await targetFile.parent.create(recursive: true);
    final tmpFile = File('${targetFile.path}.tmp');
    final existingLen = await tmpFile.exists() ? await tmpFile.length() : 0;

    final req = await _client.getUrl(url);
    if (bearerToken != null && bearerToken.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
    }
    if (existingLen > 0) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existingLen-');
    }

    final resp = await req.close();
    final isPartial = resp.statusCode == HttpStatus.partialContent;
    if (resp.statusCode != HttpStatus.ok && !isPartial) {
      throw HttpException('Download failed with HTTP ${resp.statusCode}', uri: url);
    }

    final sink = tmpFile.openWrite(mode: isPartial ? FileMode.append : FileMode.write);
    var received = isPartial ? existingLen : 0;
    final total = resp.contentLength >= 0 ? (isPartial ? existingLen + resp.contentLength : resp.contentLength) : -1;

    try {
      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    final actual = await _sha256File(tmpFile);
    if (actual != expectedSha256.toLowerCase()) {
      await tmpFile.delete();
      throw StateError('SHA-256 mismatch for ${targetFile.path}: expected $expectedSha256 got $actual');
    }
    return tmpFile.rename(targetFile.path);
  }

  static Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }
}
