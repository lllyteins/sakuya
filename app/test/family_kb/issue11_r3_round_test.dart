import 'dart:convert';

import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/family_kb/family_cloud_permissions.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:dsh_app/state/settings_state.dart';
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
}

class _FixedSettingsController extends SettingsController {
  _FixedSettingsController(this._value);
  final AppSettings _value;

  @override
  AppSettings build() => _value;
}
