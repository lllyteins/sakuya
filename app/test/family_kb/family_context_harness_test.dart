import 'package:flutter_test/flutter_test.dart';

import 'package:dsh_app/companion/family_context_harness.dart';
import 'package:dsh_app/family_kb/deepseek_delegate.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_weather.dart';

void main() {
  test('FamilyContextHarness compacts stale tool results, preserves current turn, rejects impossible single turn', () {
    final hugeTool = 'x' * 6000;
    expect(FamilyContextHarness.truncateToolResult(hugeTool).length, lessThan(5000));

    final messages = <Map<String, Object?>>[
      for (var i = 0; i < 10; i++) ...[
        {'role': 'user', 'content': '第 $i 轮问题 ' + ('内容' * 400)},
        {
          'role': 'assistant',
          'content': [
            {'type': 'tool_use', 'id': 'call_$i', 'name': 'family_kb_search', 'input': {'query': 'q$i'}},
          ],
        },
        {
          'role': 'user',
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'call_$i', 'content': '结果' * 2000},
          ],
        },
        {'role': 'assistant', 'content': '回答 $i ' + ('回复' * 400)},
      ],
      {'role': 'user', 'content': '当前最新问题'},
    ];

    final prepared = FamilyContextHarness.prepare(messages, budgetTokens: 4000, compactThreshold: 2000);
    expect(FamilyContextHarness.estimateMessagesTokens(prepared), lessThanOrEqualTo(4000));
    expect(prepared.last['content'], '当前最新问题');

    // Single turn exceeding budget throws FamilyContextBudgetExceededException.
    expect(
      () => FamilyContextHarness.prepare([
        {'role': 'user', 'content': '长文本' * 50000},
      ], budgetTokens: 1000),
      throwsA(isA<FamilyContextBudgetExceededException>()),
    );
  });

  test('FamilyWeatherRecognizer filters false positives, supports city follow-up, filters stale >48h results', () async {
    final rec = FamilyWeatherRecognizer();
    expect(rec.match('记一笔今天天气很好'), isNull);
    expect(rec.match('宝宝体温37.5度'), isNull);
    expect(rec.match('翻译一下今天天气'), isNull);

    final askCity = rec.match('今天天气怎么样');
    expect(askCity?.needsCityClarification, isTrue);

    final bj = rec.match('北京');
    expect(bj?.city, '北京');
    expect(bj?.needsCityClarification, isFalse);

    final tomorrow = rec.match('那明天呢');
    expect(tomorrow?.city, '北京');
    expect(tomorrow?.timeLabel, '明天');

    // Reset clears follow-up state.
    rec.reset();
    expect(rec.match('那明天呢'), isNull);

    final now = DateTime.utc(2026, 12, 27, 8, 0);
    final reply = await FamilyWeatherService.lookup(
      intent: tomorrow!,
      isOnline: true,
      hasApiKey: true,
      allowDelegate: true,
      allowWebLookup: true,
      now: () => now,
      search: (_) async => const [
        WebSearchResultItem(
          title: '北京明天天气预报',
          snippet: '晴，-2℃到6℃，北风3级',
          url: 'https://weather.example.com/beijing',
          date: '2026-12-27T06:00:00Z',
        ),
        WebSearchResultItem(
          title: '北京旧天气',
          snippet: '晴，10℃',
          url: 'https://weather.example.com/old',
          date: '2026-12-20T06:00:00Z',
        ),
      ],
    );
    expect(reply, contains('北京明天天气预报'));
    expect(reply, isNot(contains('北京旧天气')));
  });

  test('FamilyChatJournal CAS progress, pending tool guard, and restart recovery scope/permission checks', () {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);

    final rec = store.createLocalChatTurn(
      turnId: 't1',
      requestId: 'r1',
      sessionId: 'sess1',
      deviceId: 'dev_husband',
      scope: 'real:husband',
      readScopes: const ['real:family', 'real:husband'],
      question: 'hello',
      cloudUse: LocalChatCloudUse.delegate,
      nowMs: 1000,
    );
    expect(rec.seq, 0);

    final s1 = store.saveLocalChatTurnProgress(
      turnId: 't1',
      requestId: 'r1',
      expectedSeq: 0,
      reply: 'partial',
      cloudUse: LocalChatCloudUse.none, // must NOT downgrade delegate -> none!
    );
    expect(s1, 1);
    expect(store.getLocalChatTurn('t1')!.cloudUse, LocalChatCloudUse.delegate);

    // Stale seq fails CAS.
    expect(
      store.saveLocalChatTurnProgress(turnId: 't1', requestId: 'r1', expectedSeq: 0, reply: 'stale'),
      isNull,
    );

    // Pending tool blocks completion.
    final s2 = store.updateLocalChatTurnToolState(turnId: 't1', requestId: 'r1', expectedSeq: 1, toolState: 'pending');
    expect(s2, 2);
    expect(
      store.completeLocalChatTurn(turnId: 't1', requestId: 'r1', expectedSeq: 2, reply: 'done'),
      isFalse,
    );

    // Restart recovery requires exact device, scope, readScopes, and permitted cloud_use.
    expect(
      store.recoverableLocalChatTurns(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        readScopes: const ['real:family', 'real:husband'],
        allowDelegate: false,
        allowWeb: false,
      ),
      isEmpty,
    );
    expect(
      store.recoverableLocalChatTurns(
        deviceId: 'dev_husband',
        scope: 'real:husband',
        readScopes: const ['real:family', 'real:husband'],
        allowDelegate: true,
        allowWeb: false,
      ).length,
      1,
    );
  });
}
