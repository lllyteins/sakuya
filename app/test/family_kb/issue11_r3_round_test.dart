import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/family_kb/family_cloud_permissions.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/family_kb/family_sync_client.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/family/family_assistant_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' as sq;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('R2.1 · Normal send vs explicit cloud delegation & legacy migration', () {
    test('legacy pre-v2 prefs reset unconfirmed delegate/web true to false while preserving explicit false and other keys', () async {
      // Simulate pre-v2 user who only toggled allowLocalDistill=true, causing legacy code to persist delegate/web=true.
      SharedPreferences.setMockInitialValues({
        'family_cloud_allow_delegate': true,
        'family_cloud_allow_web': true,
        'family_cloud_allow_thermal_fallback': false,
        'family_cloud_allow_tavern_aux': false,
        'family_cloud_allow_local_distill': true,
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(familyCloudPermissionsProvider);
      await container.read(familyCloudPermissionsProvider.notifier).ready;

      final migrated = container.read(familyCloudPermissionsProvider);
      expect(migrated.allowDelegate, isFalse);
      expect(migrated.allowWebLookup, isFalse);
      expect(migrated.allowLocalDistill, isTrue);
      expect(migrated.legacyReconfirmRequired, isTrue);

      // Once user explicitly enables allowDelegate in v2, subsequent cold start preserves true.
      await container.read(familyCloudPermissionsProvider.notifier).update(allowDelegate: true);
      final container2 = ProviderContainer();
      addTearDown(container2.dispose);
      container2.read(familyCloudPermissionsProvider);
      await container2.read(familyCloudPermissionsProvider.notifier).ready;
      expect(container2.read(familyCloudPermissionsProvider).allowDelegate, isTrue);
      expect(container2.read(familyCloudPermissionsProvider).legacyReconfirmRequired, isFalse);
    });

    testWidgets('normal send with allowDelegate=true and localMind==null (or after critical eviction) sends 0 requests; explicit delegate sends 1 minimal request', (tester) async {
      SharedPreferences.setMockInitialValues({
        FamilyCloudPermissionsController.schemaVersionKey: FamilyCloudPermissionsController.currentSchemaVersion,
        'family_cloud_allow_delegate': true,
        'family_cloud_allow_web': false,
        'family_cloud_allow_thermal_fallback': false,
        'family_cloud_allow_tavern_aux': false,
        'family_cloud_allow_local_distill': false,
      });
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        kind: 'fact',
        title: 'umbrella',
        bodyText: 'umbrella PRIVATE_A',
        nowMs: 1000,
      );

      final container = ProviderContainer(
        overrides: [
          familyKbStoreProvider.overrideWithValue(store),
          settingsProvider.overrideWith(() => _FixedSettingsController(const AppSettings(apiKey: 'sk-fake'))),
          familyLocalMindProvider.overrideWithValue(null),
          familyMlxStatusProvider.overrideWith((_) async => const MlxStatus(
            loopbackPort: 18080,
            loopbackToken: 'tok',
            activeBrainSlot: 'none',
            asrLoaded: false,
            ttsLoaded: false,
            memoryFootprintMb: 0,
            thermalLevel: 'critical',
            inferenceWired: true,
          )),
        ],
      );
      addTearDown(container.dispose);
      container.read(familyCloudPermissionsProvider);
      await container.read(familyCloudPermissionsProvider.notifier).ready;
      expect(container.read(familyCloudPermissionsProvider).allowDelegate, isTrue);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: FamilyAssistantHome()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const ValueKey('family-home-input')), 'umbrella');
      final requests = <http.Request>[];
      final send = tester.widget<IconButton>(find.byKey(const ValueKey('family-home-send'))).onPressed!;
      await http.runWithClient(
        () async => send(),
        () => MockClient((request) async {
          requests.add(request);
          return http.Response('{}', 429);
        }),
      );
      await tester.pumpAndSettle();

      // 1) Normal send MUST produce 0 outbound requests even with allowDelegate=true and critical eviction.
      expect(requests, isEmpty);
      final field = tester.widget<TextField>(find.byKey(const ValueKey('family-home-input')));
      expect(field.controller?.text, 'umbrella');

      // 2) Explicit one-off delegate tap MUST produce exactly 1 minimal request with NO private KB recall or side-effect tools.
      final delegateBtn = tester.widget<TextButton>(find.byKey(const ValueKey('family-home-delegate-once')));
      await http.runWithClient(
        () async => delegateBtn.onPressed!(),
        () => MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'Cloud minimal reply'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      await tester.pumpAndSettle();

      expect(requests, hasLength(1));
      final body = requests.single.body;
      expect(body, contains('umbrella'));
      expect(body, isNot(contains('PRIVATE_A')));
      expect(body, isNot(contains('family_kb_record')));
      expect(body, isNot(contains('family_queue_mcp')));
      expect(body, isNot(contains('deepseek_web_search')));
    });
  });

  group('R3.1 / R3.2 / R3.3 · Cold-start first frame, frozen tool target, and storage actor guard', () {
    testWidgets('R3.1: cold start with wife preset never shows husband private card on frame 1 (A=0, B=0 -> A=0, B=1)', (tester) async {
      SharedPreferences.setMockInitialValues({
        FamilyDevicePresetController.prefsKey: FamilyDevicePreset.wifeSimple.deviceId,
      });
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        kind: 'fact',
        title: 'FIRST_A',
        bodyText: 'FIRST_A',
        nowMs: 1000,
      );
      store.saveLocalMemoryCard(
        deviceId: 'dev_wife',
        scope: 'real:wife',
        kind: 'fact',
        title: 'FIRST_B',
        bodyText: 'FIRST_B',
        nowMs: 2000,
      );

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
      // Frame 1 (before async preset load settles): MUST NOT leak husband FIRST_A or wife FIRST_B.
      expect(find.textContaining('FIRST_A'), findsNothing);
      expect(find.textContaining('FIRST_B'), findsNothing);
      expect(find.byKey(const ValueKey('family-home-identity-placeholder')), findsOneWidget);

      // After settle: wife FIRST_B appears, husband FIRST_A remains 0.
      await tester.pumpAndSettle();
      expect(find.textContaining('FIRST_A'), findsNothing);
      expect(find.textContaining('FIRST_B'), findsOneWidget);

      // When identity status is failed, neither member's private data is shown.
      container.read(familyDevicePresetStatusProvider.notifier).setStatus(FamilyPresetLoadStatus.failed);
      await tester.pumpAndSettle();
      expect(find.textContaining('FIRST_A'), findsNothing);
      expect(find.textContaining('FIRST_B'), findsNothing);
      expect(find.byKey(const ValueKey('family-home-identity-placeholder')), findsOneWidget);
    });

    test('R3.2: frozen private defaultScope rejects model-declared real:family across fact/episode/voice_note', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      final privateTools = companionFamilyKbTools(
        store: store,
        preset: FamilyDevicePreset.husbandStandard,
        defaultScope: 'real:husband',
        isCurrent: () => true,
        queueMcp: ({required jobId, required toolName, required args}) => '',
        onlineLookup: (_, {deep}) async => throw StateError('disabled'),
      );
      final record = privateTools.firstWhere((t) => t.definition.name == 'family_kb_record');

      for (final kind in const ['fact', 'episode', 'voice_note']) {
        final res = await record.execute(
          CompanionAgentToolCall(
            id: 'call_$kind',
            name: 'family_kb_record',
            input: {'text': 'PRIVATE_A_$kind', 'scope': 'real:family', 'kind': kind, 'source_id': '1'},
          ),
        );
        expect(res.isError, isTrue);
      }
      expect(store.listMemoryCards(scopes: const ['real:family']), isEmpty);
      expect(store.searchCardsFts('PRIVATE_A', scopes: const ['real:family']), isEmpty);
      expect(store.rawEventCount(deviceId: 'dev_husband'), 0);

      // When user explicitly chooses real:family, recording to real:family succeeds.
      final sharedTools = companionFamilyKbTools(
        store: store,
        preset: FamilyDevicePreset.husbandStandard,
        defaultScope: 'real:family',
        isCurrent: () => true,
        queueMcp: ({required jobId, required toolName, required args}) => '',
        onlineLookup: (_, {deep}) async => throw StateError('disabled'),
      );
      final sharedRecord = sharedTools.firstWhere((t) => t.definition.name == 'family_kb_record');
      final okRes = await sharedRecord.execute(
        const CompanionAgentToolCall(
          id: 'call_shared',
          name: 'family_kb_record',
          input: {'text': 'SHARED_OK', 'scope': 'real:family'},
        ),
      );
      expect(okRes.isError, isFalse);
      expect(store.listMemoryCards(scopes: const ['real:family']), hasLength(1));
    });

    test('R3.3: archiveLocalMemoryCard rejects wrong actor even when true card scope is passed, and allows shared archive once', () {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);

      final husbandCardId = store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        kind: 'fact',
        title: '私域记录',
        bodyText: '私域记录内容',
        nowMs: 1000,
      );
      final husbandEventsBefore = store.rawEventCount(deviceId: 'dev_husband');

      // dev_wife passes the card's TRUE scope ('real:husband') -> MUST be rejected.
      final crossArchive = store.archiveLocalMemoryCard(
        deviceId: 'dev_wife',
        cardId: husbandCardId,
        scope: 'real:husband',
        nowMs: 2000,
      );
      expect(crossArchive, isFalse);
      expect(store.rawEventCount(deviceId: 'dev_wife'), 0);
      expect(store.rawEventCount(deviceId: 'dev_husband'), husbandEventsBefore);
      expect(store.searchCardsFts('私域记录', scopes: const ['real:husband']), hasLength(1));

      // Shared real:family card created by dev_husband CAN be archived by authorized dev_wife once.
      final sharedCardId = store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '家庭采购',
        bodyText: '买鲜牛奶',
        nowMs: 3000,
      );
      expect(
        store.archiveLocalMemoryCard(deviceId: 'dev_wife', cardId: sharedCardId, scope: 'real:family', nowMs: 4000),
        isTrue,
      );
      expect(store.rawEventCount(deviceId: 'dev_wife'), 1);
      // Duplicate archive emits no additional event.
      expect(
        store.archiveLocalMemoryCard(deviceId: 'dev_wife', cardId: sharedCardId, scope: 'real:family', nowMs: 5000),
        isFalse,
      );
      expect(store.rawEventCount(deviceId: 'dev_wife'), 1);
    });
  });

  group('R5.1 · Legacy trimmed-empty DB upgrade seq reconciliation & peer-scoped pull cursor', () {
    test('upgrading trimmed-empty pre-watermark SQLite DB rebases offline card to seq=3 and pushes once without dropping', () async {
      final tmp = Directory.systemTemp.createTempSync('fp_r51_legacy_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dbPath = '${tmp.path}/legacy_family_kb.sqlite';

      // Build minimal f57cc14-era SQLite DB: NO device_seq_watermarks, empty raw_events, legacy hub_nas cursor=2.
      final legacyDb = sq.sqlite3.open(dbPath);
      legacyDb.execute('''
        CREATE TABLE raw_events (
          device_id TEXT NOT NULL,
          seq INTEGER NOT NULL,
          event_id TEXT NOT NULL UNIQUE,
          scope TEXT NOT NULL,
          kind TEXT NOT NULL,
          payload_json TEXT NOT NULL,
          created_at_ms INTEGER NOT NULL,
          nas_acked INTEGER NOT NULL DEFAULT 0,
          local_distilled INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (device_id, seq)
        );
        CREATE TABLE sync_cursors (
          peer_id TEXT PRIMARY KEY,
          last_pulled_seq INTEGER NOT NULL DEFAULT 0,
          last_pushed_seq INTEGER NOT NULL DEFAULT 0,
          kb_revision INTEGER NOT NULL DEFAULT 0,
          synced_at_ms INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO sync_cursors(peer_id, last_pulled_seq, last_pushed_seq, kb_revision, synced_at_ms)
        VALUES ('hub_nas', 2, 2, 1, 1000);
      ''');
      legacyDb.close();

      // Reopen with upgraded FamilyKbStore and write offline card BEFORE first handshake.
      final store = FamilyKbStore.open(dbPath);
      addTearDown(store.close);
      expect(store.rawEventCount(deviceId: 'dev_husband'), 0);

      store.saveLocalMemoryCard(
        deviceId: 'dev_husband',
        scope: 'real:family',
        kind: 'fact',
        title: '升级后首条离线卡',
        bodyText: '升级后首条离线卡内容',
        nowMs: 20000,
      );

      final pushedBatches = <List<int>>[];
      var nasKnownSeq = 2;
      final fakeNas = MockClient((req) async {
        if (req.url.path == '/family/v1/sync/handshake') {
          return http.Response(jsonEncode({'nas_known_seq': nasKnownSeq, 'kb_revision': 1}), 200);
        }
        if (req.url.path == '/family/v1/sync/push') {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          final seqs = [for (final ev in (body['events'] as List<Object?>)) ((ev! as Map)['seq'] as num).toInt()];
          pushedBatches.add(seqs);
          nasKnownSeq = seqs.isEmpty ? nasKnownSeq : seqs.last;
          return http.Response(jsonEncode({'acked_seq': nasKnownSeq, 'outbox_queued': 0}), 200);
        }
        if (req.url.path == '/family/v1/sync/pull') {
          return http.Response(jsonEncode({'kb_revision': 2, 'memory_cards': const []}), 200);
        }
        return http.Response('ok', 200);
      });

      final sync = FamilySyncClient(
        store: store,
        resolver: EndpointResolver(
          staticLanUri: Uri.parse('http://192.168.1.50:8090'),
          probe: (_) async => true,
          discover: () async => null,
        ),
        deviceId: 'dev_husband',
        bearerToken: 'tok',
        scopes: const ['real:family', 'real:husband'],
        httpClient: fakeNas,
      );

      // First sync must rebase colliding seq=1 -> seq=3 and push [3] once!
      final r1 = await sync.syncNow(now: DateTime.fromMillisecondsSinceEpoch(30000));
      expect(r1, isNotNull);
      expect(pushedBatches, [
        [3],
      ]);
      expect(r1!.pushedEvents, 1);
      expect(r1.ackedSeq, 3);
      expect(store.unackedEvents('dev_husband'), isEmpty);

      // Second sync pushes nothing (no duplicate replay).
      final r2 = await sync.syncNow(now: DateTime.fromMillisecondsSinceEpoch(31000));
      expect(r2!.pushedEvents, 0);
      expect(pushedBatches, hasLength(1));
    });

    test('switching paired NAS peer with same deviceId/scopes starts pull at since_rev=0', () async {
      final store = FamilyKbStore.open(':memory:');
      addTearDown(store.close);
      final pullRevs = <String>[];

      MockClient makeNas(int kbRev) => MockClient((req) async {
        if (req.url.path == '/family/v1/sync/handshake') {
          return http.Response(jsonEncode({'nas_known_seq': 0, 'kb_revision': kbRev}), 200);
        }
        if (req.url.path == '/family/v1/sync/pull') {
          pullRevs.add(req.url.queryParameters['since_rev'] ?? '');
          return http.Response(jsonEncode({'kb_revision': kbRev, 'memory_cards': const []}), 200);
        }
        return http.Response('ok', 200);
      });

      final syncA = FamilySyncClient(
        store: store,
        resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.50:8090'), probe: (_) async => true, discover: () async => null),
        deviceId: 'dev_husband',
        bearerToken: 'tok',
        scopes: const ['real:family', 'real:husband'],
        httpClient: makeNas(9),
      );
      await syncA.syncNow(now: DateTime.fromMillisecondsSinceEpoch(10000));
      await syncA.syncNow(now: DateTime.fromMillisecondsSinceEpoch(11000));

      final syncB = FamilySyncClient(
        store: store,
        resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.99:8090'), probe: (_) async => true, discover: () async => null),
        deviceId: 'dev_husband',
        bearerToken: 'tok',
        scopes: const ['real:family', 'real:husband'],
        httpClient: makeNas(3),
      );
      await syncB.syncNow(now: DateTime.fromMillisecondsSinceEpoch(12000));

      expect(pullRevs, ['0', '9', '0']);
    });
  });

  group('R5.2 / R5.3 · App-controlled operation ledger, conflict detection, and post-trim tombstone protection', () {
    test('R5.2: distinct calls c1/c2 reusing model source_id="1" both save; same call.id with different text returns conflict', () async {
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
      final record = tools.firstWhere((t) => t.definition.name == 'family_kb_record');

      final r1 = await record.execute(
        const CompanionAgentToolCall(
          id: 'c1',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_A', 'source_id': '1'},
        ),
      );
      final r2 = await record.execute(
        const CompanionAgentToolCall(
          id: 'c2',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_B', 'source_id': '1'},
        ),
      );
      expect(r1.isError, isFalse);
      expect(r2.isError, isFalse);

      final cards = store.listMemoryCards(scopes: const ['real:husband']);
      expect(cards.map((c) => c['body_text']).toSet(), {'PRIVATE_A', 'PRIVATE_B'});
      expect(store.rawEventCount(deviceId: 'dev_husband'), 2);

      // Replaying c1 with DIFFERENT text must fail with conflict and write nothing.
      final conflict = await record.execute(
        const CompanionAgentToolCall(
          id: 'c1',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_TAMPERED', 'source_id': '1'},
        ),
      );
      expect(conflict.isError, isTrue);
      expect(store.rawEventCount(deviceId: 'dev_husband'), 2);
      expect(store.listMemoryCards(scopes: const ['real:husband']), hasLength(2));
    });

    test('R5.3: replaying c1 after archive + trim + reopen keeps card archived with 0 FTS hits and 0 new events; new call c3 creates cleanly', () async {
      final tmp = Directory.systemTemp.createTempSync('fp_r53_tombstone_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final dbPath = '${tmp.path}/r53.sqlite';

      final store1 = FamilyKbStore.open(dbPath);
      final tools1 = companionFamilyKbTools(
        store: store1,
        preset: FamilyDevicePreset.husbandStandard,
        defaultScope: 'real:husband',
        isCurrent: () => true,
        queueMcp: ({required jobId, required toolName, required args}) => '',
        onlineLookup: (_, {deep}) async => throw StateError('disabled'),
      );
      final record1 = tools1.firstWhere((t) => t.definition.name == 'family_kb_record');

      // 1) Execute c1 -> PRIVATE_A
      final first = await record1.execute(
        const CompanionAgentToolCall(
          id: 'c1',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_A', 'source_id': '1'},
        ),
      );
      expect(first.isError, isFalse);
      final cardId = (jsonDecode(first.content) as Map<String, Object?>)['card_id']! as String;

      // 2) Archive card, ack seq 1..2, trim both raw_events, and close DB.
      expect(
        store1.archiveLocalMemoryCard(deviceId: 'dev_husband', cardId: cardId, scope: 'real:husband', nowMs: 2000),
        isTrue,
      );
      store1.markAckedUpTo('dev_husband', 2, ackedAtMs: 2000);
      expect(store1.trimAckedRawEvents(9999999), 2);
      expect(store1.rawEventCount(deviceId: 'dev_husband'), 0);
      store1.close();

      // 3) Reopen DB and replay exact same c1 -> MUST NOT resurrect archived card or emit new event!
      final store2 = FamilyKbStore.open(dbPath);
      addTearDown(store2.close);
      final tools2 = companionFamilyKbTools(
        store: store2,
        preset: FamilyDevicePreset.husbandStandard,
        defaultScope: 'real:husband',
        isCurrent: () => true,
        queueMcp: ({required jobId, required toolName, required args}) => '',
        onlineLookup: (_, {deep}) async => throw StateError('disabled'),
      );
      final record2 = tools2.firstWhere((t) => t.definition.name == 'family_kb_record');

      final replay = await record2.execute(
        const CompanionAgentToolCall(
          id: 'c1',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_A', 'source_id': '1'},
        ),
      );
      expect(replay.isError, isFalse);
      expect((jsonDecode(replay.content) as Map<String, Object?>)['outcome'], 'replayed');
      expect(store2.listMemoryCards(scopes: const ['real:husband']), isEmpty);
      expect(store2.searchCardsFts('PRIVATE_A', scopes: const ['real:husband']), isEmpty);
      expect(store2.rawEventCount(deviceId: 'dev_husband'), 0);

      // 4) A brand-new user action (new call id c3) with the same content creates exactly 1 new card + 1 upsert event.
      final fresh = await record2.execute(
        const CompanionAgentToolCall(
          id: 'c3',
          name: 'family_kb_record',
          input: {'text': 'PRIVATE_A', 'source_id': '1'},
        ),
      );
      expect(fresh.isError, isFalse);
      expect((jsonDecode(fresh.content) as Map<String, Object?>)['outcome'], 'created');
      expect(store2.listMemoryCards(scopes: const ['real:husband']), hasLength(1));
      expect(store2.rawEventCount(deviceId: 'dev_husband'), 1);
    });
  });
}

class _FixedSettingsController extends SettingsController {
  _FixedSettingsController(this._value);
  final AppSettings _value;

  @override
  AppSettings build() => _value;
}
