import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/local_kb_distiller.dart';
import 'package:dsh_app/state/family_presets.dart';

void main() {
  test('different turns using call_0 create two distinct records; same turn+step+callId replays or conflicts', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);

    final toolsTurn1 = companionFamilyKbTools(
      store: store,
      preset: FamilyDevicePreset.husbandStandard,
      isCurrent: () => true,
      operationSourceId: 'turn_1',
      operationStep: () => 1,
      queueMcp: ({required jobId, required toolName, required args}) => jobId,
      onlineLookup: (q, {deep}) async => q,
    );
    final toolsTurn2 = companionFamilyKbTools(
      store: store,
      preset: FamilyDevicePreset.husbandStandard,
      isCurrent: () => true,
      operationSourceId: 'turn_2',
      operationStep: () => 1,
      queueMcp: ({required jobId, required toolName, required args}) => jobId,
      onlineLookup: (q, {deep}) async => q,
    );

    final rec1 = toolsTurn1.firstWhere((t) => t.definition.name == 'family_kb_record');
    final rec2 = toolsTurn2.firstWhere((t) => t.definition.name == 'family_kb_record');

    // Empty call.id must be rejected.
    final emptyRes = await rec1.execute(const CompanionAgentToolCall(id: '', name: 'family_kb_record', input: {'text': 'X'}));
    expect(emptyRes.isError, isTrue);

    // Turn 1 call_0 -> creates A.
    final rA = await rec1.execute(const CompanionAgentToolCall(id: 'call_0', name: 'family_kb_record', input: {'text': 'Note A', 'kind': 'fact'}));
    expect(rA.isError, isFalse);

    // Turn 2 call_0 -> creates B (does NOT collide with Turn 1 call_0!).
    final rB = await rec2.execute(const CompanionAgentToolCall(id: 'call_0', name: 'family_kb_record', input: {'text': 'Note B', 'kind': 'fact'}));
    expect(rB.isError, isFalse);
    expect(store.countMemoryCards(deviceId: 'dev_husband'), 2);

    // Replay same Turn 1 call_0 with same payload -> replayed, still 2 cards.
    final rAReplay = await rec1.execute(const CompanionAgentToolCall(id: 'call_0', name: 'family_kb_record', input: {'text': 'Note A', 'kind': 'fact'}));
    expect(rAReplay.isError, isFalse);
    expect(store.countMemoryCards(deviceId: 'dev_husband'), 2);

    // Replay same Turn 1 call_0 with DIFFERENT content -> operation_conflict!
    final rAConflict = await rec1.execute(const CompanionAgentToolCall(id: 'call_0', name: 'family_kb_record', input: {'text': 'Tampered A', 'kind': 'fact'}));
    expect(rAConflict.isError, isTrue);
    expect(rAConflict.content, contains('operation_conflict'));

    // Changing kind to voice_note on same Turn 1 call_0 -> operation_conflict!
    final rKindConflict = await rec1.execute(const CompanionAgentToolCall(id: 'call_0', name: 'family_kb_record', input: {'text': 'Note A', 'kind': 'voice_note'}));
    expect(rKindConflict.isError, isTrue);
    expect(rKindConflict.content, contains('operation_conflict'));
  });

  test('local distillation survives event seq rebase while waiting for model and second run sends 0 requests', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    store.appendRawEvent(
      deviceId: 'dev_husband',
      eventId: 'ev_rebase_1',
      scope: 'real:family',
      kind: 'voice_note',
      payload: {'text': '宝宝今天吃了伊可新'},
      createdAtMs: 1000,
    );

    var requestCount = 0;
    final mockHttp = MockClient((req) async {
      requestCount += 1;
      // Simulate NAS handshake rebasing ev_rebase_1 from seq=1 to seq=11 while model is running!
      store.reconcileHandshakeSeq('dev_husband', 10, ackedAtMs: 2000);
      return http.Response.bytes(
        utf8.encode(jsonEncode({
          'content': [
            {
              'type': 'text',
              'text': jsonEncode({
                'cards': [
                  {
                    'scope': 'real:family',
                    'kind': 'fact',
                    'title': '伊可新',
                    'body_text': '宝宝今天吃了伊可新',
                    'evidence': [
                      {'event_id': 'ev_rebase_1', 'quote': '宝宝今天吃了伊可新'},
                    ],
                  },
                ],
                'lexicon': [],
              }),
            },
          ],
        })),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final distiller = LocalKbDistiller(
      store: store,
      deviceId: 'dev_husband',
      allowedScopes: const ['real:family', 'real:husband'],
      endpointUri: Uri.parse('http://127.0.0.1:18080/anthropic/v1/messages'),
      apiKey: 'local-token',
      model: 'gemma4_e2b',
      httpClient: mockHttp,
    );

    final first = await distiller.distillPendingLocally();
    expect(first, 1);
    expect(requestCount, 1);
    expect(store.countMemoryCards(deviceId: 'dev_husband'), 1);
    expect(store.searchCardsFts('伊可新', deviceId: 'dev_husband').length, 1);

    // Second run must send 0 requests because ev_rebase_1 was marked distilled by (device_id, event_id, scope).
    final second = await distiller.distillPendingLocally();
    expect(second, 0);
    expect(requestCount, 1);
  });
}
