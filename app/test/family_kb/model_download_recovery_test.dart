import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/model_downloader.dart';
import 'package:dsh_app/mlx/model_registry.dart';

void main() {
  test('hasVerifiedMlxModel rejects manifest-less or mismatched Gemma 4 E2B artifacts', () async {
    final tmp = await Directory.systemTemp.createTemp('gemma_verify_test_');
    addTearDown(() => tmp.delete(recursive: true));

    final dir = mlxModelDirectory(tmp, mlxGemma4E2bModelId);
    await dir.create(recursive: true);

    // Legacy safetensors without .complete.json must NEVER mark Gemma ready.
    await File('${dir.path}/config.json').writeAsString('{}');
    await File('${dir.path}/model.safetensors').writeAsBytes([1, 2, 3, 4]);
    expect(hasVerifiedMlxModel(tmp, mlxGemma4E2bModelId), isFalse);

    // Wrong revision or wrong sha256 in .complete.json must fail.
    await File('${dir.path}/$mlxCompleteManifest').writeAsString(jsonEncode({
      'version': 2,
      'model_id': mlxGemma4E2bModelId,
      'revision': 'wrong_rev',
      'files': [
        {
          'path': mlxGemma4E2bFileName,
          'size': mlxGemma4E2bFileSize,
          'sha256': mlxGemma4E2bFileSha256,
        },
      ],
    }));
    expect(hasVerifiedMlxModel(tmp, mlxGemma4E2bModelId), isFalse);
  });

  test('filterPinnedGemmaFiles rejects tampered mirror/NAS filename, size, or sha256', () {
    final valid = RemoteModelFile(
      relativePath: mlxGemma4E2bFileName,
      downloadUrl: Uri.parse('https://hf-mirror.com/$mlxGemma4E2bModelId/resolve/$mlxGemma4E2bRevision/$mlxGemma4E2bFileName'),
      sizeBytes: mlxGemma4E2bFileSize,
      expectedSha256: mlxGemma4E2bFileSha256,
    );
    final tamperedSha = RemoteModelFile(
      relativePath: mlxGemma4E2bFileName,
      downloadUrl: valid.downloadUrl,
      sizeBytes: mlxGemma4E2bFileSize,
      expectedSha256: '0' * 64,
    );
    final extraFile = RemoteModelFile(
      relativePath: 'README.md',
      downloadUrl: Uri.parse('https://hf-mirror.com/README.md'),
      sizeBytes: 100,
    );

    expect(filterPinnedGemmaFiles([extraFile, valid]).length, 1);
    expect(filterPinnedGemmaFiles([tamperedSha]), isEmpty);
  });

  test('ModelDownloader preserves partial .tmp on short EOF and resumes at exact byte offset', () async {
    final payload = List<int>.generate(1024, (i) => i % 251);
    final expectedSha = sha256.convert(payload).toString();
    var attempts = 0;
    final rangesSeen = <String?>[];

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      attempts += 1;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      rangesSeen.add(range);
      if (attempts == 1) {
        // Return only first 400 bytes then EOF (short response).
        req.response.statusCode = HttpStatus.ok;
        req.response.add(payload.sublist(0, 400));
        await req.response.close();
      } else {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 400-1023/1024');
        req.response.contentLength = payload.length - 400;
        req.response.add(payload.sublist(400));
        await req.response.close();
      }
    });

    final tmp = await Directory.systemTemp.createTemp('dl_resume_test_');
    addTearDown(() => tmp.delete(recursive: true));
    final target = File('${tmp.path}/model.litertlm');
    final downloader = ModelDownloader();
    final url = Uri.parse('http://127.0.0.1:${server.port}/model.litertlm');

    await expectLater(
      downloader.downloadVerified(
        url: url,
        targetFile: target,
        expectedSha256: expectedSha,
        expectedBytes: payload.length,
      ),
      throwsA(isA<ResumableDownloadException>()),
    );
    expect(File('${target.path}.tmp').lengthSync(), 400);

    final saved = await downloader.downloadVerified(
      url: url,
      targetFile: target,
      expectedSha256: expectedSha,
      expectedBytes: payload.length,
    );
    expect(saved.lengthSync(), payload.length);
    expect(rangesSeen, [null, 'bytes=400-']);
  });
}
