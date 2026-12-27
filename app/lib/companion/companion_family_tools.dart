import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../family_kb/family_kb_store.dart';
import '../state/family_presets.dart';
import 'companion_agent_loop.dart' show CompanionAgentToolBinding;
import 'companion_light.dart';

int _fallbackBindingCounter = 0;

/// Deterministic operation idempotency key for `family_kb_record` (Issue #11 R5 §2.1).
String familyKbRecordOperationKey({
  required String turnId,
  required int step,
  required String callId,
}) {
  final payload = jsonEncode([turnId, step, 'family_kb_record', callId]);
  final hex = sha256.convert(utf8.encode(payload)).toString();
  return 'tool_$hex';
}

/// FamilyPocket's local tools for the daily companion: search/record the
/// device's FamilyKbStore, queue NAS MCP jobs offline, and delegate public web
/// lookups to DeepSeek when configured.
List<CompanionAgentToolBinding> companionFamilyKbTools({
  required FamilyKbStore store,
  required FamilyDevicePreset preset,
  required bool Function() isCurrent,
  required String Function({
    required String jobId,
    required String toolName,
    required Map<String, Object?> args,
  }) queueMcp,
  required Future<String> Function(String query, {bool? deep}) onlineLookup,
  String? defaultScope,
  String? operationSourceId,
  int Function()? operationStep,
  DateTime Function() now = DateTime.now,
}) {
  var counter = 0;
  final effectiveTurnId = (operationSourceId != null && operationSourceId.trim().isNotEmpty)
      ? operationSourceId.trim()
      : 'binding_${++_fallbackBindingCounter}_${now().microsecondsSinceEpoch}';
  final effectiveStep = operationStep ?? () => 0;
  final authorizedScopes = FamilyKbStore.authorizedScopesForDevice(
    preset.deviceId,
    allowedScopes: preset.scopes,
  ).toList();
  final fallbackScope = (defaultScope != null && authorizedScopes.contains(defaultScope))
      ? defaultScope
      : (authorizedScopes.contains('real:family')
          ? 'real:family'
          : (authorizedScopes.isNotEmpty ? authorizedScopes.first : ''));
  CompanionAgentToolResult failure(String code, String message) => CompanionAgentToolResult(
    content: jsonEncode({'ok': false, 'code': code, 'message': message}),
    isError: true,
  );

  return [
    (
      definition: const CompanionAgentTool(
        name: 'family_kb_search',
        description:
            'Search the local family knowledge base (SQLite FTS5) for family, couple and parenting notes. '
            'Returns matching memory cards from the scopes this device may see.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string', 'minLength': 1},
            'limit': {'type': 'integer', 'minimum': 1, 'maximum': 10},
          },
          'required': ['query'],
          'additionalProperties': false,
        },
      ),
      execute: (call) async {
        if (!isCurrent()) return failure('turn_not_current', '这一轮已经结束，没有查询。');
        final query = call.input['query'];
        if (query is! String || query.trim().isEmpty) {
          return failure('invalid_arguments', 'query is required');
        }
        final rawLimit = call.input['limit'];
        final limit = rawLimit is int ? rawLimit.clamp(1, 10).toInt() : 5;
        try {
          final cards = store.searchCardsFts(
            query.trim(),
            deviceId: preset.deviceId,
            scopes: authorizedScopes,
            limit: limit,
          );
          return CompanionAgentToolResult(
            content: jsonEncode({
              'ok': true,
              'cards': [
                for (final card in cards)
                  {
                    'card_id': card['card_id'],
                    'scope': card['scope'],
                    'title': card['title'],
                    'body_text': card['body_text'],
                    'keywords_json': card['keywords_json'],
                  },
              ],
            }),
          );
        } catch (error) {
          return failure('search_failed', '查询本地家庭知识库失败：$error');
        }
      },
    ),
    (
      definition: CompanionAgentTool(
        name: 'family_kb_record',
        description:
            'Record a family note or fact (feeding, medicine, appointments, memories) in the local family '
            'knowledge base. It is appended as an L0 event and synced to the NAS on home Wi-Fi.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'text': {'type': 'string', 'minLength': 1, 'maxLength': 2000},
            'scope': {
              'type': 'string',
              'enum': defaultScope != null ? [fallbackScope] : preset.scopes,
            },
            'kind': {'type': 'string', 'enum': ['fact', 'episode', 'voice_note']},
            'source_id': {'type': 'string', 'minLength': 1, 'maxLength': 128},
          },
          'required': ['text'],
          'additionalProperties': false,
        },
      ),
      execute: (call) async {
        if (!isCurrent()) return failure('turn_not_current', '这一轮已经结束，没有记录。');
        final rawText = call.input['text'];
        if (rawText is! String || rawText.trim().isEmpty) {
          return failure('invalid_arguments', 'text is required');
        }
        final text = rawText.trim();
        if (text.length > 2000) return failure('invalid_arguments', 'text is too long');
        final rawScope = call.input['scope'];
        final declaredScope = rawScope is String ? rawScope.trim() : '';
        if (defaultScope != null && declaredScope.isNotEmpty && declaredScope != fallbackScope) {
          return failure(
            'scope_mismatch',
            '当前已锁定写入分区 $fallbackScope，模型不得改写到 $declaredScope',
          );
        }
        final scope = declaredScope.isNotEmpty ? declaredScope : fallbackScope;
        if (scope.isEmpty || !authorizedScopes.contains(scope)) {
          return failure('scope_not_allowed', 'scope $scope is not allowed for this device');
        }
        final callId = call.id.trim();
        if (callId.isEmpty) {
          return failure('invalid_call_id', 'call.id must not be empty');
        }
        final rawKind = call.input['kind'];
        var kind = 'fact';
        if (rawKind is String && const {'voice_note', 'fact', 'episode'}.contains(rawKind)) {
          kind = rawKind;
        }
        try {
          final ts = now();
          final step = effectiveStep();
          final opKey = familyKbRecordOperationKey(
            turnId: effectiveTurnId,
            step: step,
            callId: callId,
          );
          if (kind == 'fact' || kind == 'episode') {
            final result = store.saveLocalMemoryCardChecked(
              deviceId: preset.deviceId,
              sourceId: opKey,
              scope: scope,
              allowedScopes: authorizedScopes,
              kind: kind,
              title: text.length > 24 ? text.substring(0, 24) : text,
              bodyText: text,
              evidence: [
                {'quote': text, 'source': 'companion'},
              ],
              nowMs: ts.millisecondsSinceEpoch,
            );
            switch (result.outcome) {
              case SaveLocalCardOutcome.created:
              case SaveLocalCardOutcome.replayed:
                return CompanionAgentToolResult(
                  content: jsonEncode({
                    'ok': true,
                    'outcome': result.outcome.name,
                    'card_id': result.cardId,
                    'scope': scope,
                    'local_searchable': result.outcome == SaveLocalCardOutcome.created,
                    'queued_for_nas_sync': result.outcome == SaveLocalCardOutcome.created,
                  }),
                );
              case SaveLocalCardOutcome.conflict:
                return failure(
                  'operation_conflict',
                  '操作标识冲突（相同调用 ID 携带不同内容），未写入数据库。',
                );
              case SaveLocalCardOutcome.rejected:
                return failure(
                  result.reason ?? 'record_rejected',
                  '写入本地家庭知识库被拒绝：${result.reason ?? 'rejected'}',
                );
            }
          }
          final voiceResult = store.saveLocalVoiceNoteChecked(
            deviceId: preset.deviceId,
            sourceId: opKey,
            scope: scope,
            allowedScopes: authorizedScopes,
            text: text,
            source: 'companion',
            nowMs: ts.millisecondsSinceEpoch,
          );
          switch (voiceResult.outcome) {
            case SaveLocalCardOutcome.created:
            case SaveLocalCardOutcome.replayed:
              return CompanionAgentToolResult(
                content: jsonEncode({
                  'ok': true,
                  'outcome': voiceResult.outcome.name,
                  'event_id': voiceResult.cardId,
                  'scope': scope,
                  'local_distilled': false,
                  'queued_for_nas_sync': voiceResult.outcome == SaveLocalCardOutcome.created,
                }),
              );
            case SaveLocalCardOutcome.conflict:
              return failure(
                'operation_conflict',
                '操作标识冲突（相同调用 ID 携带不同内容或类型），未写入数据库。',
              );
            case SaveLocalCardOutcome.rejected:
              return failure(
                voiceResult.reason ?? 'record_rejected',
                '写入本地语音笔记被拒绝：${voiceResult.reason ?? 'rejected'}',
              );
          }
        } catch (error) {
          return failure('record_failed', '写入本地家庭知识库失败：$error');
        }
      },
    ),
    (
      definition: const CompanionAgentTool(
        name: 'family_queue_mcp',
        description:
            'Queue a NAS-queueable MCP tool call (for example agy.dispatch_coding_task or a baby album tool) '
            'in the offline mcp_outbox. It runs at home after syncing with the NAS.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'tool_name': {'type': 'string', 'minLength': 1},
            'args': {'type': 'object'},
            'job_id': {'type': 'string', 'minLength': 1},
          },
          'required': ['tool_name'],
          'additionalProperties': false,
        },
      ),
      execute: (call) async {
        if (!isCurrent()) return failure('turn_not_current', '这一轮已经结束，没有排队。');
        final rawTool = call.input['tool_name'];
        if (rawTool is! String || rawTool.trim().isEmpty) {
          return failure('invalid_arguments', 'tool_name is required');
        }
        final toolName = rawTool.trim();
        final rawArgs = call.input['args'];
        final args = rawArgs is Map ? Map<String, Object?>.from(rawArgs) : <String, Object?>{};
        final rawJob = call.input['job_id'];
        final declaredJob = rawJob is String ? rawJob.trim() : '';
        if (declaredJob.isEmpty) {
          counter += 1;
        }
        final jobId = declaredJob.isNotEmpty
            ? declaredJob
            : 'mcp_${now().microsecondsSinceEpoch}_$counter';
        try {
          final banner = queueMcp(jobId: jobId, toolName: toolName, args: args);
          return CompanionAgentToolResult(
            content: jsonEncode({'ok': true, 'job_id': jobId, 'banner': banner}),
          );
        } catch (error) {
          return failure('queue_failed', '离线排队失败：$error');
        }
      },
    ),
    (
      definition: const CompanionAgentTool(
        name: 'family_web_lookup',
        description:
            'Ask the cloud DeepSeek model for up-to-date public web information when the local model '
            'cannot answer from family memory.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string', 'minLength': 1},
            'deep_think': {'type': 'boolean'},
          },
          'required': ['query'],
          'additionalProperties': false,
        },
      ),
      execute: (call) async {
        if (!isCurrent()) return failure('turn_not_current', '这一轮已经结束，没有查询。');
        final query = call.input['query'];
        if (query is! String || query.trim().isEmpty) {
          return failure('invalid_arguments', 'query is required');
        }
        try {
          final answer = await onlineLookup(query.trim(), deep: call.input['deep_think'] == true);
          return CompanionAgentToolResult(
            content: jsonEncode({'ok': true, 'answer': answer}),
            externalWebContent: true,
          );
        } catch (error) {
          return failure('lookup_failed', '联网委派暂时不可用：$error');
        }
      },
    ),
  ];
}
