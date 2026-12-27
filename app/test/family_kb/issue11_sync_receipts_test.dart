import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_sync_client.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';

void main() {
  test('recovers interrupted push via positive receipt without resending', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    store.appendRawEvent(
      deviceId: 'dev_husband',
      eventId: 'ev_lost_ack',
      scope: 'real:family',
      kind: 'quick_note',
      payload: {'text': 'persisted on server'},
      createdAtMs: 1000,
    );
    store.markPushAttempted('dev_husband', [1], attemptPeer: 'id:hub_aaa');

    var pushCalls = 0;
    final mockHttp = MockClient((req) async {
      if (req.url.path.endsWith('/handshake')) {
        final body = jsonDecode(req.body) as Map<String, Object?>;
        expect(body['expected_hub_id'], 'hub_aaa');
        final checks = body['receipt_checks'] as List<Object?>;
        expect(checks.length, 1);
        return http.Response(
          jsonEncode({
            'hub_id': 'hub_aaa',
            'nas_known_seq': 1,
            'receipts': {'ev_lost_ack': 1},
          }),
          200,
        );
      }
      if (req.url.path.endsWith('/push')) {
        pushCalls += 1;
        return http.Response('{}', 200);
      }
      return http.Response(jsonEncode({'hub_id': 'hub_aaa', 'kb_revision': 2}), 200);
    });

    final client = FamilySyncClient(
      store: store,
      resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.20:8090'), probe: (_) async => true),
      deviceId: 'dev_husband',
      bearerToken: 'tok',
      scopes: const ['real:family', 'real:husband'],
      httpClient: mockHttp,
    );

    final report = await client.syncNow();
    expect(report, isNotNull);
    expect(report!.recoveredEvents, 1);
    expect(report.pushedEvents, 0);
    expect(pushCalls, 0);
    expect(store.unackedEvents('dev_husband'), isEmpty);
  });

  test('receipt 0 on confirmed same hub rebases and resends; mismatched hub_id throws', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    store.appendRawEvent(
      deviceId: 'dev_husband',
      eventId: 'ev_unsent',
      scope: 'real:family',
      kind: 'quick_note',
      payload: {'text': 'never arrived'},
      createdAtMs: 1000,
    );
    store.markPushAttempted('dev_husband', [1], attemptPeer: 'id:hub_aaa');

    // Wrong hub must be rejected without acking.
    final wrongHubClient = FamilySyncClient(
      store: store,
      resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.20:8090'), probe: (_) async => true),
      deviceId: 'dev_husband',
      bearerToken: 'tok',
      scopes: const ['real:family', 'real:husband'],
      httpClient: MockClient((req) async {
        return http.Response(jsonEncode({'hub_id': 'hub_bbb', 'nas_known_seq': 5}), 200);
      }),
    );
    await expectLater(wrongHubClient.syncNow(), throwsStateError);
    expect(store.unackedEvents('dev_husband').length, 1);

    // Same hub with receipt 0 -> rebases above nas_known_seq=5 and pushes as seq=6!
    var pushedSeq = 0;
    final sameHubClient = FamilySyncClient(
      store: store,
      resolver: EndpointResolver(staticLanUri: Uri.parse('http://192.168.1.99:8090'), probe: (_) async => true),
      deviceId: 'dev_husband',
      bearerToken: 'tok',
      scopes: const ['real:family', 'real:husband'],
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('/handshake')) {
          return http.Response(
            jsonEncode({
              'hub_id': 'hub_aaa',
              'nas_known_seq': 5,
              'receipts': {'ev_unsent': 0},
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/push')) {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          final evs = body['events'] as List<Object?>;
          pushedSeq = ((evs.single as Map)['seq'] as num).toInt();
          return http.Response(
            jsonEncode({
              'hub_id': 'hub_aaa',
              'acked_seq': pushedSeq,
              'confirmed_event_ids': ['ev_unsent'],
              'accepted_count': 1,
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'hub_id': 'hub_aaa', 'kb_revision': 3}), 200);
      }),
    );

    final report = await sameHubClient.syncNow();
    expect(report, isNotNull);
    expect(pushedSeq, 6);
    expect(report!.pushedEvents, 1);
    expect(report.recoveredEvents, 0);
    expect(store.unackedEvents('dev_husband'), isEmpty);
  });
}
