import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// Thrown when a transfer stops early (normal EOF or network drop) with a valid
/// partial `.tmp` file preserved on disk for byte-offset resume.
class ResumableDownloadException implements Exception {
  const ResumableDownloadException(this.receivedBytes, this.expectedBytes);
  final int receivedBytes;
  final int expectedBytes;

  @override
  String toString() => 'ResumableDownloadException($receivedBytes/$expectedBytes)';
}

/// Resumable HTTP Range downloader for public cloud (HF / hf-mirror) & NAS static models.
/// - Streams SHA-256 verification inside a background [Isolate.run] so large files
///   (e.g. 2.48 GB `.litertlm`) never block the Flutter UI isolate.
/// - Verifies `Content-Range` start offset on HTTP 206, never appends on HTTP 200,
///   retries HTTP 416 at most once from byte 0.
/// - Preserves partial `.tmp` on short EOF for accurate offset resume; deletes invalid
///   complete payloads before they can be published.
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
    bool Function()? shouldContinue,
    bool allowRetryOn416 = true,
  }) async {
    final normalizedSha = expectedSha256?.trim().toLowerCase();
    final hasSha = normalizedSha != null && normalizedSha.length == 64;

    if (await targetFile.exists()) {
      final targetLen = await targetFile.length();
      if (hasSha) {
        if ((expectedBytes == null || expectedBytes <= 0 || targetLen == expectedBytes) &&
            await sha256FileInIsolate(targetFile.path) == normalizedSha) {
          onProgress?.call(targetLen, expectedBytes ?? targetLen);
          return targetFile;
        }
      } else if (expectedBytes != null && expectedBytes > 0) {
        if (targetLen == expectedBytes && await _validIfJson(targetFile)) {
          onProgress?.call(targetLen, expectedBytes);
          return targetFile;
        }
      }
    }

    await targetFile.parent.create(recursive: true);
    final tmpFile = File('${targetFile.path}.tmp');
    if (!hasSha && await tmpFile.exists()) {
      await tmpFile.delete();
    }
    var resumeFrom = 0;
    if (hasSha && await tmpFile.exists()) {
      final tmpLen = await tmpFile.length();
      if (expectedBytes != null && expectedBytes > 0) {
        if (tmpLen > expectedBytes) {
          await tmpFile.delete();
        } else if (tmpLen == expectedBytes) {
          final actual = await sha256FileInIsolate(tmpFile.path);
          if (actual == normalizedSha) {
            onProgress?.call(tmpLen, expectedBytes);
            return tmpFile.rename(targetFile.path);
          }
          await tmpFile.delete();
        } else {
          resumeFrom = tmpLen;
        }
      } else {
        resumeFrom = tmpLen;
      }
    }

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
        shouldContinue: shouldContinue,
        allowRetryOn416: false,
      );
    }

    final isPartial = resp.statusCode == HttpStatus.partialContent;
    if (resp.statusCode != HttpStatus.ok && !isPartial) {
      await resp.drain<void>();
      throw HttpException('HTTP ${resp.statusCode}', uri: url);
    }

    if (isPartial) {
      final contentRange = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final startOffset = _parseContentRangeStart(contentRange);
      if (startOffset == null || startOffset != resumeFrom) {
        await resp.drain<void>();
        throw const FormatException('content_range_mismatch');
      }
    }

    // HTTP 200 MUST overwrite from byte 0 — never append.
    final sink = tmpFile.openWrite(mode: isPartial ? FileMode.append : FileMode.write);
    var received = isPartial ? resumeFrom : 0;
    final total = resp.contentLength >= 0
        ? (isPartial ? resumeFrom + resp.contentLength : resp.contentLength)
        : (expectedBytes ?? -1);

    try {
      await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
        if (shouldContinue != null && !shouldContinue()) {
          await sink.flush();
          throw ResumableDownloadException(received, expectedBytes ?? total);
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (expectedBytes != null && expectedBytes > 0) {
      if (received < expectedBytes) {
        // Normal short EOF: preserve partial `.tmp` for byte-offset resume!
        throw ResumableDownloadException(received, expectedBytes);
      }
      if (received > expectedBytes) {
        await tmpFile.delete();
        throw StateError('storage_size_mismatch');
      }
    }
    if (hasSha) {
      final actual = await sha256FileInIsolate(tmpFile.path);
      if (actual != normalizedSha) {
        await tmpFile.delete();
        throw StateError('source_sha256_mismatch');
      }
    } else if (!await _validIfJson(tmpFile, targetPath: targetFile.path)) {
      await tmpFile.delete();
      throw StateError('source_invalid_json');
    }
    return tmpFile.rename(targetFile.path);
  }

  static int? _parseContentRangeStart(String header) {
    final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$', caseSensitive: false).firstMatch(header.trim());
    if (m == null) return null;
    return int.tryParse(m.group(1)!);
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

  /// Computes lowercase hex SHA-256 of [filePath] in a background isolate.
  static Future<String> sha256FileInIsolate(String filePath) {
    return Isolate.run(() async {
      final digest = await sha256.bind(File(filePath).openRead()).first;
      return digest.toString().toLowerCase();
    });
  }
}
