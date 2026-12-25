import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('normalizeNasUrl validates http(s) base URLs', () {
    expect(normalizeNasUrl(' 192.168.1.20:8090 '), Uri.parse('http://192.168.1.20:8090'));
    expect(normalizeNasUrl('https://nas.example/home/'), Uri.parse('https://nas.example/home'));
    expect(normalizeNasUrl(''), isNull);
    expect(() => normalizeNasUrl('ftp://nas'), throwsFormatException);
    expect(() => normalizeNasUrl('http://user:pass@nas'), throwsFormatException);
  });

  test('companion family tools search, record, queue MCP and delegate web lookup', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    final queued = <String>[];
    String queueMcp({
      required String jobId,
      required String toolName,
      required Map<String, Object?> args,
    }) {
      queued.add(toolName);
      return '待回家同步执行 (1)';
    }

    Future<String> onlineLookup(String query, {bool? deep}) async => 'online:$query';

    final tools = companionFamilyKbTools(
      store: store,
      preset: FamilyDevicePreset.husbandStandard,
      isCurrent: () => true,
      queueMcp: queueMcp,
      onlineLookup: onlineLookup,
      now: () => DateTime.utc(2026, 12, 26, 8),
    );

    final record = tools.firstWhere((t) => t.definition.name == 'family_kb_record');
    final recorded = await record.execute(
      const CompanionAgentToolCall(
        id: 'call-1',
        name: 'family_kb_record',
        input: {'text': '宝宝今天吃了伊可新'},
      ),
    );
    expect(recorded.isError, isFalse);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 1);

    final forbidden = await record.execute(
      const CompanionAgentToolCall(
        id: 'call-2',
        name: 'family_kb_record',
        input: {'text': '私密内容', 'scope': 'real:wife'},
      ),
    );
    expect(forbidden.isError, isTrue);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 1);

    final queue = tools.firstWhere((t) => t.definition.name == 'family_queue_mcp');
    final queuedResult = await queue.execute(
      const CompanionAgentToolCall(
        id: 'call-3',
        name: 'family_queue_mcp',
        input: {
          'tool_name': 'agy.dispatch_coding_task',
          'args': {'prompt': 'fix tests'},
        },
      ),
    );
    expect(queuedResult.isError, isFalse);
    expect(queued, ['agy.dispatch_coding_task']);

    final lookup = tools.firstWhere((t) => t.definition.name == 'family_web_lookup');
    final lookedUp = await lookup.execute(
      const CompanionAgentToolCall(
        id: 'call-4',
        name: 'family_web_lookup',
        input: {'query': 'weather'},
      ),
    );
    expect(lookedUp.isError, isFalse);
    expect(lookedUp.externalWebContent, isTrue);

    final search = tools.firstWhere((t) => t.definition.name == 'family_kb_search');
    final searched = await search.execute(
      const CompanionAgentToolCall(
        id: 'call-5',
        name: 'family_kb_search',
        input: {'query': '伊可新'},
      ),
    );
    expect(searched.isError, isFalse);
  });

  test('family outbox controller queues through the MCP router and refreshes', () {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    final container = ProviderContainer(
      overrides: [familyKbStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    final label = container.read(familyOutboxProvider.notifier).enqueue(
      jobId: 'job-1',
      toolName: 'agy.dispatch_coding_task',
      args: {'prompt': 'fix build'},
    );
    expect(label, '待回家同步执行 (1)');
    expect(container.read(familyOutboxProvider), hasLength(1));
  });
}
