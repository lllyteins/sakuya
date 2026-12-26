import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Resumable HTTP Range downloader for public cloud (HF / hf-mirror) & NAS static models.
/// Downloads into `<target>.tmp`, verifies SHA-256 (for LFS/NAS blobs) or exact size + JSON
/// validity (for non-LFS metadata files), handles HTTP 416 cleanly, and atomically renames.
class ModelDownloader {
  ModelDownloader({HttpClient? client}) : _client = client ?? HttpClient();

  final HttpClient _client;

  Future<File> downloadVerified({
    required Uri url,
    required File targetFile,
    String? expectedSha256,
    int? expectedBytes,
    String? bearerToken,
    void Function(int receivedBytes, int totalBytes)? onProgress,
    bool allowRetryOn416 = true,
  }) async {
    final normalizedSha = expectedSha256?.trim().toLowerCase();
    final hasSha = normalizedSha != null && normalizedSha.length == 64;

    if (await targetFile.exists()) {
      if (hasSha) {
        if (await _sha256File(targetFile) == normalizedSha) return targetFile;
      } else if (expectedBytes != null && expectedBytes > 0) {
        if (await targetFile.length() == expectedBytes && await _validIfJson(targetFile)) {
          return targetFile;
        }
      }
    }

    await targetFile.parent.create(recursive: true);
    final tmpFile = File('${targetFile.path}.tmp');
    // Non-SHA files are small (<10 MB); always download clean from byte 0 to avoid corrupt partial merges.
    if (!hasSha && await tmpFile.exists()) {
      await tmpFile.delete();
    }
    final existingLen = (hasSha && await tmpFile.exists()) ? await tmpFile.length() : 0;
    if (hasSha && expectedBytes != null && expectedBytes > 0 && existingLen > expectedBytes) {
      await tmpFile.delete();
    }
    final resumeFrom = (hasSha && await tmpFile.exists()) ? await tmpFile.length() : 0;

    final req = await _client.getUrl(url).timeout(const Duration(seconds: 20));
    if (bearerToken != null && bearerToken.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
    }
    if (resumeFrom > 0) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$resumeFrom-');
    }

    final resp = await req.close().timeout(const Duration(seconds: 20));
    if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable && allowRetryOn416) {
      await resp.drain<void>();
      if (await tmpFile.exists()) await tmpFile.delete();
      return downloadVerified(
        url: url,
        targetFile: targetFile,
        expectedSha256: expectedSha256,
        expectedBytes: expectedBytes,
        bearerToken: bearerToken,
        onProgress: onProgress,
        allowRetryOn416: false,
      );
    }
    final isPartial = resp.statusCode == HttpStatus.partialContent;
    if (resp.statusCode != HttpStatus.ok && !isPartial) {
      await resp.drain<void>();
      throw HttpException('Download failed with HTTP ${resp.statusCode}', uri: url);
    }

    final sink = tmpFile.openWrite(mode: isPartial ? FileMode.append : FileMode.write);
    var received = isPartial ? resumeFrom : 0;
    final total = resp.contentLength >= 0
        ? (isPartial ? resumeFrom + resp.contentLength : resp.contentLength)
        : (expectedBytes ?? -1);

    try {
      await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (expectedBytes != null && expectedBytes > 0 && received != expectedBytes) {
      await tmpFile.delete();
      throw StateError('Size mismatch for ${targetFile.path}: expected $expectedBytes got $received');
    }
    if (hasSha) {
      final actual = await _sha256File(tmpFile);
      if (actual != normalizedSha) {
        await tmpFile.delete();
        throw StateError('SHA-256 mismatch for ${targetFile.path}: expected $normalizedSha got $actual');
      }
    } else if (!await _validIfJson(tmpFile, targetPath: targetFile.path)) {
      await tmpFile.delete();
      throw StateError('Invalid JSON payload downloaded for ${targetFile.path}');
    }
    return tmpFile.rename(targetFile.path);
  }

  static Future<bool> _validIfJson(File file, {String? targetPath}) async {
    final effectivePath = (targetPath ?? file.path).toLowerCase();
    if (!effectivePath.endsWith('.json')) return true;
    try {
      jsonDecode(await file.readAsString());
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }
}
