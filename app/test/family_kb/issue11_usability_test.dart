import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/family_kb/deepseek_delegate.dart';
import 'package:dsh_app/family_kb/family_cloud_permissions.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/family_kb/family_sync_client.dart';
import 'package:dsh_app/family_kb/local_kb_distiller.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/model_downloader.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/tavern/tavern_channels.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:dsh_app/ui/family/family_assistant_home.dart';
import 'package:flutter/material.dart';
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

  group('T1 · Standalone FamilyAssistantHome zero-dependency first run', () {
    testWidgets('records and searches Chinese short-word note with zero model, key, NAS, or Live2D pack', (tester) async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            familyKbStoreProvider.overrideWithValue(store),
          ],
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();

      // Standard mode exposes one-tap Tavern entry.
      expect(find.byKey(const ValueKey('family-home-open-tavern')), findsOneWidget);

      // Save note deterministically without any model or API key.
      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '记一下：蓝色雨伞在玄关第二格');
      await tester.tap(find.byKey(const ValueKey('family-home-quick-note')));
      await tester.pumpAndSettle();

      // Search by 2-character Chinese substring "雨伞".
      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '雨伞');
      await tester.tap(find.byKey(const ValueKey('family-home-quick-search')));
      await tester.pumpAndSettle();

      expect(find.textContaining('蓝色雨伞在玄关第二格'), findsAtLeastNWidgets(1));
    });

    testWidgets('hides Tavern entry in wifeSimple mode', (tester) async {
      SharedPreferences.setMockInitialValues({
        FamilyDevicePresetController.prefsKey: FamilyDevicePreset.wifeSimple.deviceId,
        'slim_mode.family_simple': true,
      });
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            familyKbStoreProvider.overrideWithValue(store),
          ],
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-home-open-tavern')), findsNothing);
    });
  });

  group('T2 · Persistence across restart, Chinese short words, sourceId dedup, scope & expiry', () {
    test('survives DB close/reopen, matches Chinese substrings, deduplicates retries, filters expired & cross-scope', () {
      final tmp = Directory.systemTemp.createTempSync('fp_t2_db_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dbPath = '${tmp.path}/family_kb.sqlite';

      final store1 = FamilyKbStore.open(dbPath);
      final id1 = store1.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        sourceId: 'note-umbrella',
        scope: 'real:family',
        kind: 'fact',
        title: '蓝色雨伞在玄关第二格',
        bodyText: '蓝色雨伞在玄关第二格',
        nowMs: 10000,
      );
      // Retry with same sourceId must not create a second card or raw_event.
      final id2 = store1.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        sourceId: 'note-umbrella',
        scope: 'real:family',
        kind: 'fact',
        title: '蓝色雨伞在玄关第二格',
        bodyText: '蓝色雨伞在玄关第二格',
        nowMs: 10001,
      );
      expect(id2, id1);
      expect(store1.rawEventCount(deviceId: 'dev_husband'), 1);

      // Private husband note & expired family note must not leak into real:wife search.
      store1.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        kind: 'fact',
        title: '雨伞礼物',
        bodyText: '藏了一把折叠雨伞准备送惊喜',
        nowMs: 10002,
      );
      store1.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '过期雨伞提醒',
        bodyText: '上周借出去的雨伞已还',
        expiresAtMs: 5000,
        nowMs: 4000,
      );
      store1.close();

      // Reopen database to verify persistence across process restart.
      final store2 = FamilyKbStore.open(dbPath);
      addTearDown(store2.close);

      final wifeHits = store2.searchCardsFts('雨伞', scopes: const ['real:family', 'real:wife'], nowMs: 20000);
      expect(wifeHits.length, 1);
      expect(wifeHits.single['card_id'], id1);
      expect(wifeHits.single['scope'], 'real:family');
      expect(wifeHits.single['body_text'], '蓝色雨伞在玄关第二格');

      // Archiving removes it from recall.
      store2.archiveLocalMemoryCard(deviceId: 'dev_husband', cardId: id1, scope: 'real:family', nowMs: 25000);
      expect(store2.searchCardsFts('雨伞', scopes: const ['real:family'], nowMs: 30000), isEmpty);
    });
  });

  group('T3 · File readiness & invalid JSON rejection', () {
    test('ModelDownloader rejects corrupt JSON downloaded into .json.tmp', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final tmp = Directory.systemTemp.createTempSync('fp_t3_json_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.write('<html>not json</html>');
        await req.response.close();
      });

      final dl = ModelDownloader();
      final dest = File('${tmp.path}/config.json');
      await expectLater(
        () => dl.downloadVerified(
          url: Uri.parse('http://127.0.0.1:${server.port}/config.json'),
          targetFile: dest,
        ),
        throwsA(isA<StateError>()),
      );
      expect(dest.existsSync(), isFalse);
    });

    test('hasVerifiedMlxModel rejects v2 .complete.json when a file length is corrupted', () {
      final tmp = Directory.systemTemp.createTempSync('fp_t3_v2_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dir = mlxModelDirectory(tmp, mlxQwen35ModelId)..createSync(recursive: true);
      File('${dir.path}/config.json').writeAsStringSync('{"ok":true}');
      File('${dir.path}/model.safetensors').writeAsBytesSync([1, 2, 3, 4]);
      File('${dir.path}/$mlxCompleteManifest').writeAsStringSync(
        jsonEncode({
          'version': 2,
          'model_id': mlxQwen35ModelId,
          'files': [
            {'path': 'config.json', 'size': 11},
            {'path': 'model.safetensors', 'size': 999}, // mismatch!
          ],
        }),
      );
      expect(hasVerifiedMlxModel(tmp, mlxQwen35ModelId), isFalse);
    });
  });

  group('T5 · Cloud boundary, LocalKbDistiller strict scope/event_id, & Tavern deferAuxiliary', () {
    test('LocalKbDistiller rejects missing event_id and unauthorized cross-scope lexicon', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      store.appendRawEvent(
        deviceId: 'dev_husband',
        eventId: 'ev-h1',
        scope: 'real:husband',
        kind: 'voice_note',
        payload: {'text': '明天给老婆买花'},
        createdAtMs: 1000,
      );

      final client = MockClient((req) async {
        final modelJson = jsonEncode({
          'cards': [
            {
              // Missing event_id must be rejected (no batchCorpus fallback).
              'card_id': 'bad-no-id',
              'scope': 'real:husband',
              'kind': 'fact',
              'title': '买花',
              'body_text': '明天给老婆买花',
              'evidence': [
                {'quote': '明天给老婆买花'},
              ],
            },
            {
              // Valid event_id & verbatim quote.
              'card_id': 'good-h1',
              'scope': 'real:husband',
              'kind': 'fact',
              'title': '买花',
              'body_text': '明天给老婆买花',
              'evidence': [
                {'event_id': 'ev-h1', 'quote': '明天给老婆买花'},
              ],
            },
          ],
          'lexicon': [
            // Cross-scope real:family term emitted during real:husband batch must be rejected.
            {'term': '私密词', 'pinyin_norm': 'simici', 'scope': 'real:family'},
          ],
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
        allowedScopes: const ['real:family', 'real:husband'],
        endpointUri: Uri.parse('http://127.0.0.1:9999/anthropic/v1/messages'),
        apiKey: 'tok',
        model: 'qwen35_4b',
        httpClient: client,
      );
      final saved = await distiller.distillPendingLocally();
      expect(saved, 1);
      expect(store.listMemoryCards(scopes: const ['real:husband']).map((c) => c['card_id']), ['good-h1']);
      expect(store.listLexiconEntries(scopes: const ['real:family']), isEmpty);
    });

    test('CompanionMind thermal fallback requires allowCloudFallback and mlx_local honors exact token budget', () {
      final local = CompanionMind.onDeviceQwen35(loopbackPort: 18080, loopbackToken: 'tok');
      expect(local.allowance(300), 300);

      final blocked = local.effectiveForThermal('serious', deepSeekApiKey: 'sk-test', allowCloudFallback: false);
      expect(blocked.provider, 'mlx_local');

      final allowed = local.effectiveForThermal('serious', deepSeekApiKey: 'sk-test', allowCloudFallback: true);
      expect(allowed.provider, 'deepseek');
    });

    test('tavernModelConfig sets deferAuxiliary=true when offline or allowCloudAuxiliary=false', () {
      final settings = const TavernSettings(preferLocalGemma: true);
      final mlx = const MlxStatus(
        loopbackPort: 18080,
        loopbackToken: 'tok',
        activeBrainSlot: tavernLocalGemma4Model,
        asrLoaded: false,
        ttsLoaded: false,
        memoryFootprintMb: 2600,
        thermalLevel: 'nominal',
        inferenceWired: true,
      );

      final denied = tavernModelConfig(
        settings,
        appKey: () => 'sk-test',
        keys: _EmptyChannelKeys(),
        localMlx: mlx,
        localGemmaReady: true,
        online: true,
        allowCloudAuxiliary: false,
      );
      expect(denied.auxiliary, isNull);
      expect(denied.deferAuxiliary, isTrue);

      final authorized = tavernModelConfig(
        settings,
        appKey: () => 'sk-test',
        keys: _EmptyChannelKeys(),
        localMlx: mlx,
        localGemmaReady: true,
        online: true,
        allowCloudAuxiliary: true,
      );
      expect(authorized.auxiliary, isNotNull);
      expect(authorized.deferAuxiliary, isFalse);
    });
  });

  group('R2 · Fail-closed cloud permissions & zero unauthorized DeepSeek traffic', () {
    test('FamilyCloudPermissions defaults all 5 switches to false and DeepSeekDelegate respects allowWebSearch=false', () async {
      const defaults = FamilyCloudPermissions();
      expect(defaults.allowDelegate, isFalse);
      expect(defaults.allowWebLookup, isFalse);
      expect(defaults.allowThermalFallback, isFalse);
      expect(defaults.allowTavernAuxiliary, isFalse);
      expect(defaults.allowLocalDistill, isFalse);

      // Default CompanionMind.effectiveForThermal must not fall back to cloud unless authorized.
      final local = CompanionMind.onDeviceQwen35(loopbackPort: 18080, loopbackToken: 'tok');
      expect(local.effectiveForThermal('critical', deepSeekApiKey: 'sk-test').provider, 'mlx_local');

      Map<String, Object?>? capturedBody;
      final delegate = DeepSeekDelegate(
        apiKey: 'sk-test',
        httpClient: MockClient((req) async {
          capturedBody = jsonDecode(req.body) as Map<String, Object?>;
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': '纯推理回答'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final answer = await delegate.askOnline(query: '算一下复利', allowWebSearch: false);
      expect(answer, '纯推理回答');
      expect(capturedBody?.containsKey('tools'), isFalse);
    });

    testWidgets('FamilyAssistantHome never calls DeepSeek when API key is set but all cloud switches are OFF', (tester) async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      final settings = AppSettings(apiKey: 'sk-should-not-send');

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            familyKbStoreProvider.overrideWithValue(store),
            settingsProvider.overrideWith(() => _FixedSettingsController(settings)),
          ],
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '帮我总结今天行程');
      await tester.tap(find.byKey(const ValueKey('family-home-send')));
      await tester.pumpAndSettle();

      // Must stay offline with honest banner and preserve user draft instead of calling cloud.
      expect(find.textContaining('云端 DeepSeek 委派已关闭'), findsOneWidget);
      final field = tester.widget<TextField>(find.byKey(const ValueKey('family-home-input')));
      expect(field.controller?.text, '帮我总结今天行程');
    });
  });

  group('R3 · Scope & identity isolation across presets and tools', () {
    test('companionFamilyKbTools honors explicit defaultScope=real:husband and DB rejects cross-scope overwrite/archive', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      final tools = companionFamilyKbTools(
        store: store,
        preset: FamilyDevicePreset.husbandStandard,
        defaultScope: 'real:husband',
        isCurrent: () => true,
        queueMcp: ({required jobId, required toolName, required args}) => '',
        onlineLookup: (_, {deep}) async => throw StateError('disabled'),
      );
      final recordTool = tools.firstWhere((t) => t.definition.name == 'family_kb_record');
      final res = await recordTool.execute(
        const CompanionAgentToolCall(id: 'c1', name: 'family_kb_record', input: {'text': '给老婆买生日项链'}),
      );
      expect(res.isError, isFalse);
      final payload = jsonDecode(res.content) as Map<String, Object?>;
      expect(payload['scope'], 'real:husband');
      final cardId = payload['card_id']! as String;

      // Cross-scope upsert with same card_id must be rejected.
      final overwritten = store.upsertMemoryCard({
        'card_id': cardId,
        'scope': 'real:family',
        'kind': 'fact',
        'status': 'current',
        'current_basis_seq': 0,
        'title': 'tampered',
        'body_text': 'tampered',
        'updated_at_ms': DateTime.now().millisecondsSinceEpoch + 1000,
      });
      expect(overwritten, isFalse);

      // Cross-scope archive must fail and emit no card_delete event.
      final beforeEvents = store.rawEventCount(deviceId: 'dev_husband');
      final badArchive = store.archiveLocalMemoryCard(
        deviceId: 'dev_wife',
        cardId: cardId,
        scope: 'real:wife',
      );
      expect(badArchive, isFalse);
      expect(store.rawEventCount(deviceId: 'dev_wife'), 0);
      expect(store.rawEventCount(deviceId: 'dev_husband'), beforeEvents);

      // Unauthorized family_web_lookup must return isError=true.
      final webTool = tools.firstWhere((t) => t.definition.name == 'family_web_lookup');
      final webRes = await webTool.execute(
        const CompanionAgentToolCall(id: 'c2', name: 'family_web_lookup', input: {'query': '天气'}),
      );
      expect(webRes.isError, isTrue);
    });

    testWidgets('switching preset from husband to wife clears husband private feed immediately', (tester) async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      final container = ProviderContainer(
        overrides: [
          familyKbStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();

      // Switch active scope chip from real:family -> real:husband and record private note.
      await tester.tap(find.byKey(const ValueKey('family-home-scope-chip')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '男主私密惊喜礼物');
      await tester.tap(find.byKey(const ValueKey('family-home-quick-note')));
      await tester.pumpAndSettle();
      expect(find.textContaining('男主私密惊喜礼物'), findsOneWidget);

      // Switch device preset to wifeSimple -> husband private note must vanish from UI.
      await container.read(familyDevicePresetProvider.notifier).select(FamilyDevicePreset.wifeSimple);
      await tester.pumpAndSettle();
      expect(find.textContaining('男主私密惊喜礼物'), findsNothing);
    });
  });

  group('R5 · Unique operation IDs & persistent monotonic seq high-water mark', () {
    testWidgets('R5a: A -> undo -> re-record A in same minute emits [card_upsert, card_delete, card_upsert]', (tester) async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            familyKbStoreProvider.overrideWithValue(store),
          ],
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();

      // 1) Record A
      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '周五晚上买牛奶');
      await tester.tap(find.byKey(const ValueKey('family-home-quick-note')));
      await tester.pumpAndSettle();

      // 2) Undo A
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();

      // 3) Re-record identical A in the same minute
      await tester.enterText(find.byKey(const ValueKey('family-home-input')), '周五晚上买牛奶');
      await tester.tap(find.byKey(const ValueKey('family-home-quick-note')));
      await tester.pumpAndSettle();

      final events = store.unackedEvents('dev_husband');
      expect(events.map((e) => e['kind']).toList(), ['card_upsert', 'card_delete', 'card_upsert']);
      expect(store.searchCardsFts('牛奶', scopes: const ['real:family']), hasLength(1));
    });

    test('R5b: trimming acked seq 1..2 preserves high-water mark so new event gets seq 3 and pushes to NAS', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '旧记录1',
        bodyText: '旧记录1',
        nowMs: 1000,
      );
      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '旧记录2',
        bodyText: '旧记录2',
        nowMs: 2000,
      );
      store.markAckedUpTo('dev_husband', 2);
      final trimmed = store.trimAckedRawEvents(5000);
      expect(trimmed, 2);
      expect(store.rawEventCount(deviceId: 'dev_husband'), 0);

      // New card after full trim MUST allocate seq = 3 (never reset to 1).
      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '裁剪后新记录',
        bodyText: '裁剪后新记录',
        nowMs: 10000,
      );
      final unacked = store.unackedEvents('dev_husband', afterSeq: 2);
      expect(unacked, hasLength(1));
      expect(unacked.single['seq'], 3);

      // Verify FamilySyncClient pushes seq=3 to fake NAS whose nas_known_seq is 2.
      final pushedSeqs = <int>[];
      final fakeNas = MockClient((req) async {
        if (req.url.path == '/family/v1/sync/handshake') {
          return http.Response(jsonEncode({'nas_known_seq': 2, 'kb_revision': 1}), 200);
        }
        if (req.url.path == '/family/v1/sync/push') {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          for (final ev in (body['events'] as List<Object?>)) {
            pushedSeqs.add(((ev! as Map)['seq'] as num).toInt());
          }
          return http.Response(jsonEncode({'acked_seq': 3, 'outbox_queued': 0}), 200);
        }
        if (req.url.path == '/family/v1/sync/pull') {
          return http.Response(jsonEncode({'kb_revision': 2, 'memory_cards': const []}), 200);
        }
        return http.Response('ok', 200);
      });

      final resolver = EndpointResolver(
        staticLanUri: Uri.parse('http://192.168.1.50:8090'),
        probe: (_) async => true,
        discover: () async => null,
      );
      final sync = FamilySyncClient(
        store: store,
        resolver: resolver,
        deviceId: 'dev_husband',
        bearerToken: 'tok',
        scopes: const ['real:family', 'real:husband'],
        httpClient: fakeNas,
      );
      final report = await sync.syncNow(now: DateTime.fromMillisecondsSinceEpoch(20000));
      expect(report, isNotNull);
      expect(pushedSeqs, [3]);
      expect(report!.ackedSeq, 3);
    });
  });
}

class _FixedSettingsController extends SettingsController {
  _FixedSettingsController(this._value);
  final AppSettings _value;

  @override
  AppSettings build() => _value;
}

class _EmptyChannelKeys implements TavernChannelKeys {
  @override
  Future<String?> read(String id) async => null;

  @override
  Future<void> write(String id, String key) async {}

  @override
  Future<void> delete(String id) async {}

  @override
  Future<Map<String, String>> readHeaders(String id) async => const {};

  @override
  Future<void> writeHeaders(String id, Map<String, String> headers) async {}
}

