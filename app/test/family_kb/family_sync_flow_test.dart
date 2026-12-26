import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/family_kb/deepseek_delegate.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_sync_client.dart';
import 'package:dsh_app/mcp_outbox/mcp_outbox_router.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Phase 3 gate: 50 offline events -> NAS Wi-Fi sync -> mcp_outbox delivery -> 14-day L0 trim', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);

    final now = DateTime.utc(2026, 12, 25, 12, 0, 0);
    final oldMs = now.subtract(const Duration(days: 20)).millisecondsSinceEpoch;
    final recentMs = now.subtract(const Duration(days: 2)).millisecondsSinceEpoch;

    // 1. Record 50 offline L0 raw_events (20 older than 14 days, 30 recent).
    for (var i = 1; i <= 50; i++) {
      final seq = store.appendRawEvent(
        deviceId: 'dev_husband',
        eventId: 'ev-$i',
        scope: i.isEven ? 'real:family' : 'real:husband',
        kind: 'voice_note',
        payload: {'text': 'offline note #$i'},
        createdAtMs: i <= 20 ? oldMs : recentMs,
      );
      expect(seq, i);
    }
    expect(store.rawEventCount(deviceId: 'dev_husband'), 50);

    // Queue an offline nas_queueable MCP job while away from home.
    final router = McpOutboxRouter(store: store);
    final banner = router.queueOfflineCall(
      jobId: 'job-agy-1',
      toolName: 'agy.dispatch_coding_task',
      args: {'repo': 'sakuya', 'prompt': 'fix build'},
    );
    expect(banner, '待回家同步执行 (1)');

    // 2. Spin up a local mock NAS hub implementing /family/v1/sync/*.
    var nasReceivedEvents = 0;
    var nasReceivedOutbox = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final path = req.uri.path;
      if (path == '/healthz') {
        req.response
          ..statusCode = HttpStatus.ok
          ..write('{"status":"ok"}');
      } else if (path == '/family/v1/sync/handshake') {
        req.response
          ..statusCode = HttpStatus.ok
          ..write(jsonEncode({
            'nas_known_seq': 0,
            'kb_revision': 7,
            'needs_pull': true,
            'latest_lexicon_ts': now.millisecondsSinceEpoch,
            'outbox_updates_count': 1,
          }));
      } else if (path == '/family/v1/sync/push') {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, Object?>;
        final evs = body['events']! as List<Object?>;
        final jobs = body['outbox_jobs']! as List<Object?>;
        nasReceivedEvents += evs.length;
        nasReceivedOutbox += jobs.length;
        final maxSeq = evs.isEmpty ? 0 : (evs.last! as Map)['seq'] as int;
        req.response
          ..statusCode = HttpStatus.ok
          ..write(jsonEncode({
            'acked_seq': maxSeq,
            'accepted_count': evs.length,
            'outbox_queued': jobs.length,
          }));
      } else if (path == '/family/v1/sync/pull') {
        req.response
          ..statusCode = HttpStatus.ok
          ..write(jsonEncode({
            'kb_revision': 7,
            'memory_cards': [
              {
                'card_id': 'card-vit',
                'scope': 'real:family',
                'kind': 'fact',
                'status': 'current',
                'row_rev': 1,
                'current_basis_seq': 50,
                'title': '宝宝维生素',
                'body_text': '每天早上吃一粒伊可新',
                'keywords_json': '["伊可新","维生素"]',
                'evidence_json': '[{"event_id":"ev-50","quote":"offline note #50","said_at_ms":1}]',
                'pinned': 1,
                'updated_at_ms': now.millisecondsSinceEpoch,
              },
            ],
            'lexicon_entries': [
              {
                'term': '伊可新',
                'scope': 'real:family',
                'category': 'baby_med',
                'pinyin_norm': 'yikexin',
                'wrong_aliases': '["一棵心"]',
                'logit_boost': 2.5,
                'hit_count': 3,
                'updated_at_ms': now.millisecondsSinceEpoch,
              },
            ],
            'face_anchors': <Object?>[],
            'mcp_tools_catalog': <Object?>[],
            'mcp_outbox': [
              {
                'job_id': 'job-agy-1',
                'tool_name': 'agy.dispatch_coding_task',
                'args_json': '{}',
                'state': 'done',
                'result_summary': 'PR ready for review',
                'created_at_ms': recentMs,
                'updated_at_ms': now.millisecondsSinceEpoch,
              },
            ],
          }));
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });

    final hubUri = Uri.parse('http://127.0.0.1:${server.port}');
    final resolver = EndpointResolver(staticLanUri: hubUri);
    final syncClient = FamilySyncClient(
      store: store,
      resolver: resolver,
      deviceId: 'dev_husband',
      bearerToken: 'tok-h',
      scopes: const ['real:family', 'real:husband'],
    );

    // 3. Execute home Wi-Fi sync catch-up.
    final report = await syncClient.syncNow(now: now);
    expect(report, isNotNull);
    expect(nasReceivedEvents, 50);
    expect(nasReceivedOutbox, 1);
    expect(report!.ackedSeq, 50);
    expect(report.pushedEvents, 50);
    expect(report.pushedOutbox, 1);
    expect(report.pulledCards, 1);
    expect(report.pulledLexicon, 1);
    expect(report.kbRevision, 7);

    // 4. Verify retention is measured by ack time and never trims events pending local distillation:
    // on day 0 (just acked, not yet locally distilled), 0 events are trimmed.
    expect(report.trimmedRawEvents, 0);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 50);

    // Once events 1..20 complete local distillation and 15 days elapse after NAS ack,
    // exactly those 20 events are trimmed while 21..50 remain protected.
    store.markLocalDistilledUpTo('dev_husband', 20);
    final laterReport = await syncClient.syncNow(now: now.add(const Duration(days: 15)));
    expect(laterReport!.trimmedRawEvents, 20);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 30);
    expect(store.queuedMcpOutbox(), isEmpty);

    // Verify FTS5 search and <2ms pinyin homophone hint (both alias and multi-word sliding window).
    final hits = store.searchCardsFts('伊可新', scopes: const ['real:family']);
    expect(hits, hasLength(1));
    final hints = store.nearHomophoneHints('今天给宝宝吃了一棵心', 'yikexin');
    expect(hints, isNotEmpty);
    expect(hints.first, contains('伊可新'));
    final sentenceHints = store.nearHomophoneHints('今天晚上给宝宝吃一颗新维生素', 'jintianwanshanggeibaobaochiyikexinweishengsu');
    expect(sentenceHints, isNotEmpty);
    expect(sentenceHints.first, contains('伊可新'));

    store.recordLexiconCorrection(
      wrongTerm: '波特姆斯',
      correctTerm: 'botmux',
      correctPinyinNorm: 'botmux',
      deviceId: 'dev_husband',
      nowMs: now.millisecondsSinceEpoch,
    );
    expect(store.nearHomophoneHints('给波特姆斯发消息', 'botemusi').first, contains('botmux'));
    final lexFixEvents = store.unackedEvents('dev_husband').where((e) => e['kind'] == 'lexicon_fix').toList();
    expect(lexFixEvents, hasLength(1));
  });

  test('3-scope family memory rules, Top-K MCP selection, and DeepSeek thinking strip', () {
    expect(isRealMemoryScope('real'), isTrue);
    expect(isRealMemoryScope('real:family'), isTrue);
    expect(isRealMemoryScope('real:husband'), isTrue);
    expect(isRealMemoryScope('real:wife'), isTrue);
    expect(isRealMemoryScope('story'), isFalse);

    final catalog = [
      const McpCatalogTool(
        toolName: 'agy.dispatch_coding_task',
        serverId: 'agy',
        deliveryMode: 'nas_queueable',
        description: 'code',
        inputSchemaJson: '{}',
        embedding: [1, 0, 0],
      ),
      const McpCatalogTool(
        toolName: 'baby_album.record',
        serverId: 'baby_album',
        deliveryMode: 'nas_queueable',
        description: 'baby',
        inputSchemaJson: '{}',
        embedding: [0, 1, 0],
      ),
      const McpCatalogTool(
        toolName: 'other.tool',
        serverId: 'other',
        deliveryMode: 'nas_realtime',
        description: 'other',
        inputSchemaJson: '{}',
        embedding: [0, 0, 1],
      ),
      const McpCatalogTool(
        toolName: 'irrelevant.tool',
        serverId: 'x',
        deliveryMode: 'nas_realtime',
        description: 'x',
        inputSchemaJson: '{}',
        embedding: [-1, 0, 0],
      ),
    ];
    final top3 = McpOutboxRouter.selectTopK([0.95, 0.2, 0.0], catalog, k: 3);
    expect(top3.map((t) => t.toolName).toList(), [
      'agy.dispatch_coding_task',
      'baby_album.record',
      'other.tool',
    ]);

    final cleaned = DeepSeekDelegate.extractCleanText({
      'content': [
        {'type': 'thinking', 'thinking': 'internal chain of thought'},
        {'type': 'text', 'text': '伊可新建议每天上午随餐服用一粒。'},
      ],
    });
    expect(cleaned, '伊可新建议每天上午随餐服用一粒。');
  });
}
