import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dsh_app/family_kb/family_cloud_permissions.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/family_kb/family_sync_client.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/family/family_assistant_home.dart';

void main() {
  test('missing family_device_preset defaults to husbandStandard, unknown/wrong-type fails closed', () async {
    // 1. Missing key -> first install defaults to husbandStandard.
    SharedPreferences.setMockInitialValues({});
    final c1 = ProviderContainer();
    addTearDown(c1.dispose);
    expect(c1.read(familyDevicePresetProvider).deviceId, '');
    expect(c1.read(familyDevicePresetProvider).scopes, isEmpty);
    await c1.read(familyDevicePresetProvider.notifier).ready;
    expect(c1.read(familyDevicePresetStatusProvider), FamilyPresetLoadStatus.ready);
    expect(c1.read(familyDevicePresetProvider).deviceId, 'dev_husband');

    // 2. Unknown ID -> failed, empty permissions placeholder.
    SharedPreferences.setMockInitialValues({'family_device_preset': 'dev_unknown_admin'});
    final c2 = ProviderContainer();
    addTearDown(c2.dispose);
    await c2.read(familyDevicePresetProvider.notifier).ready;
    expect(c2.read(familyDevicePresetStatusProvider), FamilyPresetLoadStatus.failed);
    expect(c2.read(familyDevicePresetProvider).deviceId, '');
    expect(c2.read(familyDevicePresetProvider).scopes, isEmpty);

    // 3. Wrong type (int) -> failed, empty permissions placeholder.
    SharedPreferences.setMockInitialValues({'family_device_preset': 123});
    final c3 = ProviderContainer();
    addTearDown(c3.dispose);
    await c3.read(familyDevicePresetProvider.notifier).ready;
    expect(c3.read(familyDevicePresetStatusProvider), FamilyPresetLoadStatus.failed);
    expect(c3.read(familyDevicePresetProvider).scopes, isEmpty);

    // Manual recovery succeeds.
    await c3.read(familyDevicePresetProvider.notifier).select(FamilyDevicePreset.wifeSimple);
    expect(c3.read(familyDevicePresetStatusProvider), FamilyPresetLoadStatus.ready);
    expect(c3.read(familyDevicePresetProvider).deviceId, 'dev_wife');
  });

  test('familyIdentityProvider creates a distinct object across A -> B -> A transitions', () async {
    SharedPreferences.setMockInitialValues({'family_device_preset': 'dev_husband'});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(familyDevicePresetProvider.notifier).ready;

    final idA1 = container.read(familyIdentityProvider);
    await container.read(familyDevicePresetProvider.notifier).select(FamilyDevicePreset.wifeSimple);
    final idB = container.read(familyIdentityProvider);
    await container.read(familyDevicePresetProvider.notifier).select(FamilyDevicePreset.husbandStandard);
    final idA2 = container.read(familyIdentityProvider);

    expect(idA1.deviceId, 'dev_husband');
    expect(idB.deviceId, 'dev_wife');
    expect(idA2.deviceId, 'dev_husband');
    expect(identical(idA1, idA2), isFalse);
  });

  test('authorizedScopesForDevice intersects caller scopes with device canonical scopes', () {
    final wifeAuthorized = FamilyKbStore.authorizedScopesForDevice(
      'dev_wife',
      allowedScopes: ['real:family', 'real:husband', 'real:wife'],
    );
    expect(wifeAuthorized, {'real:family', 'real:wife'});
    expect(wifeAuthorized.contains('real:husband'), isFalse);

    final emptyAuthorized = FamilyKbStore.authorizedScopesForDevice(
      '',
      allowedScopes: ['real:family'],
    );
    expect(emptyAuthorized, isEmpty);
  });

  test('switching identity mid-handshake (A -> B -> A) cancels old push and pull (0 calls)', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    store.appendRawEvent(
      deviceId: 'dev_husband',
      eventId: 'ev_1',
      scope: 'real:family',
      kind: 'quick_note',
      payload: {'text': 'hello'},
      createdAtMs: 1000,
    );

    final hsStarted = Completer<void>();
    final hsRelease = Completer<void>();
    var pushCalls = 0;
    var pullCalls = 0;
    var currentToken = Object();
    final capturedToken = currentToken;

    final mockHttp = MockClient((req) async {
      if (req.url.path.endsWith('/handshake')) {
        hsStarted.complete();
        await hsRelease.future;
        return http.Response(jsonEncode({'hub_id': 'hub123', 'nas_known_seq': 0}), 200);
      }
      if (req.url.path.endsWith('/push')) {
        pushCalls += 1;
        return http.Response(jsonEncode({'hub_id': 'hub123', 'acked_seq': 1, 'confirmed_event_ids': ['ev_1']}), 200);
      }
      if (req.url.path.endsWith('/pull')) {
        pullCalls += 1;
        return http.Response(jsonEncode({'hub_id': 'hub123', 'kb_revision': 1}), 200);
      }
      return http.Response('not found', 404);
    });

    final client = FamilySyncClient(
      store: store,
      resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.20:8090'), probe: (_) async => true),
      deviceId: 'dev_husband',
      bearerToken: 'tok',
      scopes: const ['real:family', 'real:husband'],
      isCurrent: () => identical(currentToken, capturedToken),
      httpClient: mockHttp,
    );

    final syncFuture = client.syncNow();
    await hsStarted.future;
    // Simulate A -> B -> A identity switch while handshake is in flight.
    currentToken = Object();
    currentToken = Object();
    hsRelease.complete();

    final report = await syncFuture;
    expect(report, isNull);
    expect(pushCalls, 0);
    expect(pullCalls, 0);
  });

  testWidgets('one-shot delegation: draft A -> edit to B invalidates old confirmation; re-confirm sends only B once', (tester) async {
    SharedPreferences.setMockInitialValues({
      'family_device_preset': 'dev_husband',
      FamilyCloudPermissionsController.schemaVersionKey: 2,
      'family_cloud_allow_delegate': true,
    });
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);

    final sentPrompts = <String>[];
    final mockClient = MockClient((req) async {
      final body = jsonDecode(req.body) as Map<String, Object?>;
      final msgs = body['messages'] as List<Object?>;
      final first = msgs.first as Map<String, Object?>;
      sentPrompts.add(first['content']! as String);
      return http.Response(
        jsonEncode({
          'content': [
            {'type': 'text', 'text': 'Cloud reply for ${first['content']}'},
          ],
        }),
        200,
      );
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          familyKbStoreProvider.overrideWithValue(store),
          familyLocalMindProvider.overrideWithValue(null),
          settingsProvider.overrideWith(() => _FixedKeySettings('sk-test-key')),
        ],
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: FamilyAssistantHome(httpClientFactory: () => mockClient),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Enter draft A and tap send -> creates one-shot confirmation for A.
    await tester.enterText(find.byKey(const ValueKey('family-home-input')), 'Draft A question');
    await tester.tap(find.byKey(const ValueKey('family-home-send')));
    await tester.pumpAndSettle();

    // Edit draft to B -> old confirmation for A MUST send 0 times.
    await tester.enterText(find.byKey(const ValueKey('family-home-input')), 'Draft B question');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('family-home-delegate-once')).first);
    await tester.pumpAndSettle();
    expect(sentPrompts, isEmpty);

    // Wait for brief notice to dismiss so send button is unobstructed, then send B and confirm -> sends B once.
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('family-home-send')));
    await tester.pumpAndSettle();
    final confirmB = find.byKey(const ValueKey('family-home-delegate-once')).last;
    await tester.ensureVisible(confirmB);
    await tester.pumpAndSettle();
    await tester.tap(confirmB);
    await tester.pumpAndSettle();
    expect(sentPrompts, ['Draft B question']);
  });
}

class _FixedKeySettings extends SettingsController {
  _FixedKeySettings(this._key);
  final String _key;

  @override
  AppSettings build() => AppSettings(apiKey: _key);
}
