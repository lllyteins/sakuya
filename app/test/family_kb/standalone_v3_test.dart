import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/family_kb/local_kb_distiller.dart';
import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/model_downloader.dart';
import 'package:dsh_app/mlx/model_registry.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('ModelRegistry & HuggingFace parser', () {
    test('parseHuggingFaceModelFiles filters weight/config files and separates LFS sha256 vs non-LFS size', () {
      final shaHex = List.filled(64, 'a').join();
      final data = <String, Object?>{
        'sha': 'rev12345',
        'siblings': [
          {'rfilename': 'config.json', 'size': 1280},
          {'rfilename': 'tokenizer.json', 'size': 4096},
          {
            'rfilename': 'model.safetensors',
            'size': 5242880,
            'lfs': {'sha256': shaHex, 'size': 5242880},
          },
          {'rfilename': 'samples/demo.wav', 'size': 99999},
          {'rfilename': 'pytorch_model.pt', 'size': 999999},
          {'rfilename': '.gitattributes', 'size': 123},
        ],
      };
      final files = parseHuggingFaceModelFiles(
        hubBase: Uri.parse('https://hf-mirror.com'),
        repoId: 'mlx-community/Qwen3.5-4B-4bit',
        data: data,
      );
      expect(files.map((f) => f.relativePath).toList(), [
        'config.json',
        'tokenizer.json',
        'model.safetensors',
      ]);
      expect(files[0].expectedSha256, isNull);
      expect(files[0].sizeBytes, 1280);
      expect(files[2].expectedSha256, shaHex);
      expect(files[2].sizeBytes, 5242880);
      expect(
        files[2].downloadUrl.toString(),
        'https://hf-mirror.com/mlx-community/Qwen3.5-4B-4bit/resolve/rev12345/model.safetensors',
      );
    });

    test('ModelSourceResolver falls back NAS -> hf-mirror -> huggingface and rejects nasOnly when unpaired', () async {
      final shaHex = List.filled(64, 'b').join();
      final requestedHosts = <String>[];
      final client = MockClient((req) async {
        requestedHosts.add(req.url.host);
        if (req.url.host == 'hf-mirror.com') {
          return http.Response('upstream timeout', 503);
        }
        if (req.url.host == 'huggingface.co') {
          return http.Response(
            jsonEncode({
              'sha': 'abc999',
              'siblings': [
                {'rfilename': 'config.json', 'size': 12},
                {
                  'rfilename': 'model.safetensors',
                  'size': 4,
                  'lfs': {'sha256': shaHex, 'size': 4},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final resolver = ModelSourceResolver(client: client);
      final manifest = await resolver.resolve(
        modelId: 'mlx-community/Qwen3.5-4B-4bit',
        preference: ModelRegistryPreference.auto,
        preferChineseMirror: true,
      );
      expect(requestedHosts, ['hf-mirror.com', 'huggingface.co']);
      expect(manifest.files.length, 2);
      expect(manifest.files.first.downloadUrl.host, 'huggingface.co');

      await expectLater(
        () => resolver.resolve(
          modelId: 'mlx-community/Qwen3.5-4B-4bit',
          preference: ModelRegistryPreference.nasOnly,
          preferChineseMirror: true,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('ModelDownloader HTTP 416 retry & JSON validation', () {
    test('retries from scratch on HTTP 416 and verifies sha256 + JSON syntax', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final tmp = Directory.systemTemp.createTempSync('fp_v3_dl_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final payloadBytes = utf8.encode('{"architectures":["Qwen3"],"ok":true}');
      final expectedHash = sha256.convert(payloadBytes).toString();
      final dest = File('${tmp.path}/config.json');
      // Seed a partial .tmp file smaller than expectedBytes so Range header is sent,
      // then server responds 416 on first attempt to verify clean restart.
      File('${dest.path}.tmp').writeAsBytesSync(payloadBytes.sublist(0, 5));

      var attempts = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        attempts++;
        if (attempts == 1 && req.headers.value(HttpHeaders.rangeHeader) != null) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentLength = payloadBytes.length;
        req.response.add(payloadBytes);
        await req.response.close();
      });

      final dl = ModelDownloader();
      final out = await dl.downloadVerified(
        url: Uri.parse('http://127.0.0.1:${server.port}/config.json'),
        targetFile: dest,
        expectedSha256: expectedHash,
        expectedBytes: payloadBytes.length,
      );
      expect(attempts, 2);
      expect(out.existsSync(), isTrue);
      expect(out.readAsBytesSync(), payloadBytes);
    });
  });

  group('FamilyKbStore standalone write-through & FTS scope pushdown', () {
    test('SQL scope filter runs before LIMIT so private cards do not crowd out shared cards', () {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      // Insert 10 husband-private cards with the same keyword, plus 1 shared family card.
      for (var i = 0; i < 10; i++) {
        store.saveLocalMemoryCard(
          deviceId: 'dev_husband',
          cardId: 'priv-$i',
          scope: 'real:husband',
          kind: 'fact',
          title: '工作 五联疫苗 记录 $i',
          bodyText: '出差前接种 五联疫苗 记录 $i',
          keywords: const ['五联疫苗'],
          nowMs: 1000 + i,
        );
      }
      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        cardId: 'fam-1',
        scope: 'real:family',
        kind: 'fact',
        title: '宝宝 五联疫苗',
        bodyText: '下周二打 五联疫苗',
        keywords: const ['五联疫苗'],
        nowMs: 2000,
      );

      final hits = store.searchCardsFts('五联疫苗', scopes: const ['real:family'], limit: 3);
      expect(hits.length, 1);
      expect(hits.single['card_id'], 'fam-1');
    });

    test('saveLocalMemoryCard, archiveLocalMemoryCard, and saveLocalLexiconEntry write locally and queue raw_events', () {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      final cardId = store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        cardId: 'card-milk',
        scope: 'real:family',
        kind: 'fact',
        title: '宝宝奶粉',
        bodyText: '已经换到2段',
        nowMs: 5000,
      );
      expect(cardId, 'card-milk');
      expect(store.searchCardsFts('宝宝奶粉', scopes: const ['real:family']), hasLength(1));

      // Older standalone timestamp must not overwrite newer local card.
      final staleApplied = store.upsertMemoryCard({
        'card_id': 'card-milk',
        'scope': 'real:family',
        'kind': 'fact',
        'status': 'current',
        'current_basis_seq': 0,
        'title': '宝宝奶粉',
        'body_text': '旧的1段',
        'updated_at_ms': 4000,
      });
      expect(staleApplied, isFalse);

      store.archiveLocalMemoryCard(
        deviceId: 'dev_husband',
        cardId: 'card-milk',
        scope: 'real:family',
        nowMs: 6000,
      );
      expect(store.searchCardsFts('宝宝奶粉', scopes: const ['real:family']), isEmpty);

      store.saveLocalLexiconEntry(
        deviceId: 'dev_husband',
        term: '糯米',
        pinyinNorm: 'nuomi',
        scope: 'real:family',
        wrongAliases: const ['诺米'],
        nowMs: 7000,
      );
      expect(store.listLexiconEntries(scopes: const ['real:family']), hasLength(1));

      final queued = store.unackedEvents('dev_husband');
      expect(queued.map((e) => e['kind']).toList(), [
        'card_upsert',
        'card_delete',
        'lexicon_upsert',
      ]);
    });
  });

  group('LocalKbDistiller & quiet unpaired NAS posture', () {
    test('LocalKbDistiller validates verbatim quotes, writes local cards, and marks local_distilled = 1', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      store.appendRawEvent(
        deviceId: 'dev_husband',
        eventId: 'ev-1',
        scope: 'real:family',
        kind: 'voice_note',
        payload: {'text': '宝宝今天换了二段奶粉，喝得很香'},
        createdAtMs: 10000,
      );

      final client = MockClient((req) async {
        final modelJson = jsonEncode({
          'cards': [
            {
              'card_id': 'distilled-milk',
              'scope': 'real:family',
              'kind': 'fact',
              'title': '宝宝换二段奶粉',
              'body_text': '宝宝今天换了二段奶粉',
              'keywords': ['奶粉', '二段'],
              'evidence': [
                {'event_id': 'ev-1', 'quote': '宝宝今天换了二段奶粉'},
              ],
            },
            {
              // Hallucinated quote not present in source text: must be rejected.
              'card_id': 'hallucinated-card',
              'scope': 'real:family',
              'kind': 'fact',
              'title': '虚构内容',
              'body_text': '凭空编造',
              'evidence': [
                {'event_id': 'ev-1', 'quote': '完全不存在的原文'},
              ],
            },
          ],
          'lexicon': [],
        });
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': modelJson},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final distiller = LocalKbDistiller(
        store: store,
        deviceId: 'dev_husband',
        allowedScopes: const ['real:family'],
        endpointUri: Uri.parse('http://127.0.0.1:9999/anthropic/v1/messages'),
        apiKey: 'test-token',
        model: 'qwen3.5-4b',
        httpClient: client,
      );

      final count = await distiller.distillPendingLocally();
      expect(count, 1);
      final cards = store.listMemoryCards(scopes: const ['real:family']);
      expect(cards.map((c) => c['card_id']).toList(), ['distilled-milk']);
      expect(store.pendingLocalDistillEvents(deviceId: 'dev_husband'), isEmpty);
    });

    test('Unpaired NAS stays completely quiet: zero Bonjour discovery and syncNow returns null with no error', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await container.read(nasEndpointConfigProvider.notifier).ready;
      final cfg = container.read(nasEndpointConfigProvider);
      expect(isNasPaired(cfg), isFalse);
      expect(cfg.autoDiscoverLan, isFalse);

      final resolved = await container.read(endpointResolverProvider).resolve();
      expect(resolved, isNull);

      final report = await container.read(familySyncControllerProvider.notifier).syncNow();
      expect(report, isNull);
      expect(container.read(familySyncControllerProvider).error, isNull);
    });
  });

  group('Round 9 model integrity & saveLocalFaceAnchor', () {
    test('hasVerifiedMlxModel rejects .downloading sentinel and partial multi-shard index', () {
      final tmp = Directory.systemTemp.createTempSync('fp_v3_verify_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final dir = mlxModelDirectory(tmp, mlxQwen35ModelId)..createSync(recursive: true);
      File('${dir.path}/config.json').writeAsStringSync('{"ok":true}');
      File('${dir.path}/model-00001-of-00002.safetensors').writeAsBytesSync([1, 2, 3]);
      File('${dir.path}/model.safetensors.index.json').writeAsStringSync(
        jsonEncode({
          'weight_map': {
            'layer.0': 'model-00001-of-00002.safetensors',
            'layer.1': 'model-00002-of-00002.safetensors',
          },
        }),
      );
      // Missing shard 2 -> must be false.
      expect(hasVerifiedMlxModel(tmp, mlxQwen35ModelId), isFalse);

      // Add shard 2 -> valid.
      File('${dir.path}/model-00002-of-00002.safetensors').writeAsBytesSync([4, 5, 6]);
      expect(hasVerifiedMlxModel(tmp, mlxQwen35ModelId), isTrue);

      // Active .downloading sentinel -> must be false.
      final sentinel = File('${dir.path}/$mlxDownloadingSentinel')..writeAsStringSync(mlxQwen35ModelId);
      expect(hasVerifiedMlxModel(tmp, mlxQwen35ModelId), isFalse);
      sentinel.deleteSync();
      expect(hasVerifiedMlxModel(tmp, mlxQwen35ModelId), isTrue);
    });

    test('saveLocalFaceAnchor writes face_anchors and queues real:family face_anchor_upsert event', () {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      final embed = List<int>.filled(512 * 4, 7);
      store.saveLocalFaceAnchor(
        deviceId: 'dev_husband',
        anchorId: 'face-baby-1',
        personId: 'baby',
        displayName: '糯米',
        ageStageTag: '12m',
        embeddingF32Bytes: embed,
        nowMs: 9000,
      );

      final queued = store.unackedEvents('dev_husband');
      expect(queued, hasLength(1));
      expect(queued.single['kind'], 'face_anchor_upsert');
      expect(queued.single['scope'], 'real:family');
      final payload = jsonDecode(queued.single['payload_json']! as String) as Map<String, Object?>;
      expect(payload['active'], 1);
      expect(payload['embedding_f32_b64'], base64Encode(embed));
    });
  });
}

