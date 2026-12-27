// Standalone-First FamilyPocket text home (Issue #11 R5 §1, §5, §6, §7):
// Works out of the box with zero DSH host, zero NAS, and zero DeepSeek API key.
// Deterministic offline "记一笔" / "查记录", scope switching, single Gemma 4 E2B
// readiness & manual reload, one-shot revocable cloud delegation, real-time
// weather lookup, single temporary photo/audio attachment, and crash-recoverable
// local chat journal.

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../companion/companion_family_tools.dart';
import '../../companion/companion_light.dart';
import '../../companion/family_context_harness.dart';
import '../../companion/family_media.dart';
import '../../family_kb/deepseek_delegate.dart';
import '../../family_kb/family_cloud_permissions.dart';
import '../../family_kb/family_kb_store.dart';
import '../../family_kb/family_model_download.dart';
import '../../family_kb/family_providers.dart';
import '../../family_kb/family_weather.dart';
import '../../l10n/l10n.dart';
import '../../mlx/mlx_channel.dart';
import '../../mlx/mlx_models.dart';
import '../../mlx/mlx_slot_arbiter.dart';
import '../../state/app_mode_state.dart';
import '../../state/settings_state.dart';
import '../../state/slim_mode_state.dart';
import '../common/brief_notice.dart';
import '../modes/mode_switch.dart' show appModePage;
import '../settings/family_pocket_page.dart';
import '../settings/settings_screen.dart';
import '../theme/app_icons.dart';
import 'family_media_sheet.dart';

/// Stable system prompt per `(identity, writeScope)` so local Gemma KV prefix stays cacheable.
String familyChatSystemPrompt({
  required String writeScope,
  required List<String> allowedScopes,
}) =>
    '你是 FamilyPocket 家庭日常助手，回答简洁直接、自然中文。\n'
    '当前默认记事分区：$writeScope；允许访问分区：${allowedScopes.join(", ")}。\n'
    '当用户让你记住某件事时，调用 family_kb_record；查询家庭记录时调用 family_kb_search。';

class _PendingDelegation {
  _PendingDelegation({
    required this.identity,
    required this.draftRevision,
    required this.query,
    required this.permEpoch,
    required this.apiKey,
  });

  final FamilyIdentity identity;
  final int draftRevision;
  final String query;
  final int permEpoch;
  final String apiKey;
  bool dispatched = false;
}

class _FeedEntry {
  const _FeedEntry({
    required this.id,
    required this.role,
    required this.text,
    this.badge,
    this.cardId,
    this.cardScope,
    this.delegation,
    this.liveText,
  });

  final String id;
  final String role; // 'user' | 'assistant' | 'note' | 'search' | 'system'
  final String text;
  final String? badge;
  final String? cardId;
  final String? cardScope;
  final _PendingDelegation? delegation;
  final ValueNotifier<String>? liveText;
}

String _randomSessionUuidNoHyphens() {
  final rng = Random.secure();
  final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

class FamilyAssistantHome extends ConsumerStatefulWidget {
  const FamilyAssistantHome({super.key, this.httpClientFactory});

  /// Injectable HTTP client factory for deterministic tests.
  final http.Client Function()? httpClientFactory;

  @override
  ConsumerState<FamilyAssistantHome> createState() => _FamilyAssistantHomeState();
}

class _FamilyAssistantHomeState extends ConsumerState<FamilyAssistantHome> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _feed = <_FeedEntry>[];
  final _history = <Map<String, Object?>>[];
  final _weather = FamilyWeatherRecognizer();
  final _liveNotifiers = <ValueNotifier<String>>[];

  FamilyIdentity? _ownerIdentity;
  String _sessionTag = _randomSessionUuidNoHyphens();
  String? _selectedScope;
  FamilyMediaAttachment? _attachment;
  String? _lastEmptyFailedTurnId;

  String _lastDraftText = '';
  int _draftRevision = 0;
  int _permEpoch = 0;
  bool? _lastAllowDelegate;
  String? _lastApiKey;

  bool _busy = false;
  bool _reloadingModel = false;
  int _turnCounter = 0;
  int _recordSeq = 0;

  @override
  void initState() {
    super.initState();
    _input.addListener(_onInputChanged);
  }

  @override
  void dispose() {
    _input.removeListener(_onInputChanged);
    _input.dispose();
    _scroll.dispose();
    for (final n in _liveNotifiers) {
      n.dispose();
    }
    super.dispose();
  }

  static String _t(String zh, String en) => AppLocale.isChinese ? zh : en;

  void _onInputChanged() {
    // Cursor/selection movement does NOT increment draftRevision; only text edits do.
    if (_input.text != _lastDraftText) {
      _lastDraftText = _input.text;
      _draftRevision += 1;
    }
  }

  void _invalidateDraftRevision() {
    _draftRevision += 1;
  }

  void _resetForIdentitySwitch(FamilyIdentity nextIdentity) {
    _ownerIdentity = nextIdentity;
    _sessionTag = _randomSessionUuidNoHyphens();
    _turnCounter += 1;
    _busy = false;
    _selectedScope = null;
    _attachment = null;
    _lastEmptyFailedTurnId = null;
    _weather.reset();
    _feed.clear();
    _history.clear();
    _input.clear();
    _lastDraftText = '';
    _draftRevision += 1;
  }

  String _scopeLabel(String scope) => switch (scope) {
        'real:family' => _t('家庭共享', 'Family'),
        'real:husband' => _t('男主私域', 'Husband'),
        'real:wife' => _t('女主私域', 'Wife'),
        _ => scope,
      };

  String _activeScope(List<String> allowed) {
    if (allowed.isEmpty) return '';
    if (_selectedScope != null && allowed.contains(_selectedScope)) return _selectedScope!;
    return allowed.contains('real:family') ? 'real:family' : allowed.first;
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  http.Client _newHttpClient() => widget.httpClientFactory?.call() ?? http.Client();

  /// Deterministic offline "记一笔" — zero model, zero API key, zero NAS required.
  void _quickRecord() {
    final identity = ref.read(familyIdentityProvider);
    if (!identity.confirmed) return;
    final text = _input.text.trim();
    if (text.isEmpty) {
      showBriefNotice(context, _t('请先输入要记录的内容', 'Enter a note first'));
      return;
    }
    final scope = _activeScope(identity.scopes);
    if (scope.isEmpty) return;
    final store = ref.read(familyKbStoreProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cleanText = text.replaceFirst(RegExp(r'^记一下[：:\s]*'), '').trim();
    final body = cleanText.isEmpty ? text : cleanText;
    final title = body.length > 24 ? body.substring(0, 24) : body;
    _recordSeq += 1;
    final sourceId = 'op_${nowMs}_$_recordSeq';
    final cardId = store.saveLocalMemoryCard(
      deviceId: identity.deviceId,
      sourceId: sourceId,
      scope: scope,
      allowedScopes: identity.scopes,
      kind: 'fact',
      title: title,
      bodyText: body,
      evidence: [
        {'quote': body, 'source': 'quick_note'},
      ],
      nowMs: nowMs,
    );
    _input.clear();
    _invalidateDraftRevision();
    setState(() {
      _attachment = null;
      _feed.add(_FeedEntry(
        id: 'note_${nowMs}_$_recordSeq',
        role: 'note',
        text: body,
        badge: '${_t('已记入本机', 'Saved locally')} · ${_scopeLabel(scope)}',
        cardId: cardId,
        cardScope: scope,
      ));
    });
    _scrollToBottom();
  }

  /// Deterministic offline "查记录" — searches local SQLite across allowed scopes.
  void _quickSearch() {
    final identity = ref.read(familyIdentityProvider);
    if (!identity.confirmed) return;
    final query = _input.text.trim();
    final store = ref.read(familyKbStoreProvider);
    final hits = query.isEmpty
        ? store.listMemoryCards(deviceId: identity.deviceId, scopes: identity.scopes, limit: 8)
        : store.searchCardsFts(query, deviceId: identity.deviceId, scopes: identity.scopes, limit: 8);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    setState(() {
      if (hits.isEmpty) {
        _feed.add(_FeedEntry(
          id: 'search_$nowMs',
          role: 'search',
          text: query.isEmpty
              ? _t('本机知识库暂无记录，输入内容后点「记一笔」即可保存。', 'No local records yet. Type a note and tap Save Note.')
              : _t('未找到包含「$query」的记录。', 'No records matching "$query".'),
          badge: _t('本机查询', 'Local search'),
        ));
      } else {
        final lines = [
          for (final c in hits)
            '• [${_scopeLabel((c['scope'] as String?) ?? '')}] ${c['body_text'] ?? c['title'] ?? ''}',
        ];
        _feed.add(_FeedEntry(
          id: 'search_$nowMs',
          role: 'search',
          text: lines.join('\n'),
          badge: query.isEmpty
              ? _t('最近 ${hits.length} 条记录', 'Latest ${hits.length} records')
              : _t('找到 ${hits.length} 条匹配「$query」', '${hits.length} match(es) for "$query"'),
        ));
      }
    });
    _scrollToBottom();
  }

  void _archiveCard(String cardId, String scope) {
    final identity = ref.read(familyIdentityProvider);
    if (!identity.confirmed || !identity.scopes.contains(scope)) {
      showBriefNotice(context, _t('当前成员身份无权操作该分区记录', 'Current member cannot archive this scope'));
      return;
    }
    final archived = ref.read(familyKbStoreProvider).archiveLocalMemoryCard(
          deviceId: identity.deviceId,
          cardId: cardId,
          scope: scope,
          allowedScopes: identity.scopes,
        );
    if (!archived) return;
    setState(() {
      _feed.removeWhere((e) => e.cardId == cardId);
    });
    showBriefNotice(context, _t('已撤销并归档该记录', 'Record archived'));
  }

  Future<void> _sendToAssistant() async {
    final identity = ref.read(familyIdentityProvider);
    if (!identity.confirmed || _busy) return;
    final text = _input.text.trim();
    final attachment = _attachment;
    // Empty text draft is allowed ONLY for audio-only attachment.
    if (text.isEmpty && (attachment == null || attachment.kind != FamilyMediaKind.audio)) {
      return;
    }

    final store = ref.read(familyKbStoreProvider);
    final settings = ref.read(settingsProvider);
    final cloudPerms = ref.read(familyCloudPermissionsProvider);
    final mlxStatus = ref.read(familyMlxStatusProvider).asData?.value;
    final localMind = ref.read(familyLocalMindProvider);

    // 1. Real-time weather recognition runs BEFORE normal local generation.
    if (attachment == null && text.isNotEmpty) {
      final weatherIntent = _weather.match(text);
      if (weatherIntent != null) {
        await _handleWeatherTurn(
          identity: identity,
          text: text,
          intent: weatherIntent,
          cloudPerms: cloudPerms,
          apiKey: settings.apiKey.trim(),
        );
        return;
      }
    }

    // 2. Local Gemma 4 E2B is the ONLY normal chat route; thermal/memory/missing weights
    // NEVER implicitly route everyday chat to cloud.
    final activeMind = (localMind != null && localMind.isTrustedLocalGemma && mlxStatus?.thermalLevel != 'critical')
        ? localMind
        : null;

    if (activeMind == null) {
      final apiKey = settings.apiKey.trim();
      final canDelegateOnce = attachment == null && cloudPerms.allowDelegate && apiKey.isNotEmpty && text.isNotEmpty;
      final hasKeyButDenied = !cloudPerms.allowDelegate && apiKey.isNotEmpty;
      final pending = canDelegateOnce
          ? _PendingDelegation(
              identity: identity,
              draftRevision: _draftRevision,
              query: text,
              permEpoch: _permEpoch,
              apiKey: apiKey,
            )
          : null;
      setState(() {
        _feed.add(_FeedEntry(
          id: 'sys_${DateTime.now().millisecondsSinceEpoch}',
          role: 'system',
          text: mlxStatus?.thermalLevel == 'critical'
              ? _t(
                  '机身过热已暂停端侧推理。你可以继续「记一笔」或「查记录」，冷却后将恢复本机 Gemma 4 E2B。',
                  'Device is too warm for on-device inference. Offline Save Note / Search still work.',
                )
              : canDelegateOnce
                  ? _t(
                      '端侧 Gemma 4 E2B 尚未就绪。普通发送不会自动上传本地记录；如需仅将当前这一句交给云端，请点击下方「仅本次委派 DeepSeek」。',
                      'On-device Gemma 4 E2B is not ready. Normal send never uploads local records; tap Delegate Once below to send only this prompt.',
                    )
                  : hasKeyButDenied
                      ? _t(
                          '端侧 Gemma 4 E2B 尚未就绪，且云端 DeepSeek 委派已关闭（不自动上传）。你可以点「记一笔」/「查记录」，或在「模型与知识库」中下载本机模型或开启云端委派。',
                          'On-device Gemma 4 E2B is not ready and cloud delegation is off.',
                        )
                      : _t(
                          '尚未就绪端侧 Gemma 4 E2B，也未开启云端 DeepSeek 委派。你可以直接点「记一笔」或「查记录」，或点右上角下载本机模型。',
                          'On-device Gemma 4 E2B is not ready and cloud delegation is off.',
                        ),
          badge: _t('离线就绪 · 未加载本机模型', 'Offline ready · No local model loaded'),
          delegation: pending,
        ));
      });
      _scrollToBottom();
      return;
    }

    final turnNum = ++_turnCounter;
    final scope = _activeScope(identity.scopes);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final turnId = 'turn_${identity.deviceId}_${nowMs}_$turnNum';
    final requestId = 'req_${nowMs}_${_randomSessionUuidNoHyphens().substring(0, 12)}';
    final userDisplay = attachment == null
        ? text
        : (text.isEmpty ? attachment.persistencePlaceholder : '$text ${attachment.persistencePlaceholder}');

    bool isTurnCurrent() =>
        mounted &&
        _turnCounter == turnNum &&
        identical(ref.read(familyIdentityProvider), identity);

    // Persist pending turn BEFORE dispatching to local Gemma.
    final journalRecord = store.createLocalChatTurn(
      turnId: turnId,
      requestId: requestId,
      sessionId: _sessionTag,
      deviceId: identity.deviceId,
      scope: scope,
      readScopes: identity.scopes,
      question: userDisplay,
      replaceEmptyFailedTurnId: _lastEmptyFailedTurnId,
      nowMs: nowMs,
    );
    _lastEmptyFailedTurnId = null;
    var journalSeq = journalRecord.seq;

    // Bounded local KB recall attached to the current user message (system prompt stays stable!).
    final recalled = text.isNotEmpty
        ? store.searchCardsFts(text, deviceId: identity.deviceId, scopes: identity.scopes, limit: 4)
        : const <Map<String, Object?>>[];
    final recallPrefix = formatFamilyRecallPrefix(recalled);
    final userTextForModel = '$recallPrefix$text'.trim();
    final systemPrompt = familyChatSystemPrompt(writeScope: scope, allowedScopes: identity.scopes);

    final liveReply = ValueNotifier<String>('');
    _liveNotifiers.add(liveReply);

    final userMsgId = 'u_${nowMs}_$turnNum';
    final assistantMsgId = 'a_${nowMs}_$turnNum';

    _input.clear();
    _invalidateDraftRevision();
    setState(() {
      _busy = true;
      _attachment = null;
      _feed.add(_FeedEntry(id: userMsgId, role: 'user', text: userDisplay));
      _feed.add(_FeedEntry(
        id: assistantMsgId,
        role: 'assistant',
        text: '',
        liveText: liveReply,
        badge: _t('端侧 Gemma 4 E2B', 'On-device Gemma 4 E2B'),
      ));
    });

    final historySnapshotLen = _history.length;
    final userRequestMessage = <String, Object?>{
      'role': 'user',
      'content': attachment != null ? attachment.toAnthropicBlocks(userTextForModel) : userTextForModel,
    };
    _history.add(userRequestMessage);
    _scrollToBottom();

    var stepCounter = 0;
    final seenCalls = <String>{};
    var anyToolDispatched = false;

    final tools = companionFamilyKbTools(
      store: store,
      preset: identity.preset,
      defaultScope: scope,
      operationSourceId: turnId,
      operationStep: () => stepCounter,
      isCurrent: isTurnCurrent,
      queueMcp: ({required jobId, required toolName, required args}) =>
          ref.read(familyOutboxProvider.notifier).enqueue(jobId: jobId, toolName: toolName, args: args),
      onlineLookup: (query, {bool? deep}) async {
        final livePerms = ref.read(familyCloudPermissionsProvider);
        if (!livePerms.allowDelegate) {
          throw StateError(_t('当前未授权云端委派。', 'Cloud delegation is disabled.'));
        }
        final delegate = ref.read(familyDeepSeekDelegateProvider);
        if (delegate == null) {
          throw StateError(_t('未配置 DeepSeek API Key。', 'DeepSeek API key not configured.'));
        }
        return delegate.askOnline(
          query: query,
          needDeepThink: deep ?? false,
          allowWebSearch: livePerms.allowWebLookup,
        );
      },
    );

    final sessionMind = attachment == null
        ? activeMind.copyWith(headers: {'x-fp-session': _sessionTag})
        : activeMind;

    final client = _newHttpClient();
    var replyText = '';
    var savedChars = 0;
    var lastSaveMs = 0;
    try {
      var rounds = 0;
      while (rounds < 6 && isTurnCurrent()) {
        rounds++;
        stepCounter = rounds;
        final preparedMessages = FamilyContextHarness.prepare(_history);
        CompanionAgentMessage? finalMsg;
        final stream = streamCompanionAgentReply(
          client: client,
          mind: sessionMind,
          system: systemPrompt,
          messages: preparedMessages,
          tools: [for (final t in tools) t.definition],
          maxTokens: 768,
          onMessage: (m) => finalMsg = m,
        );
        await for (final delta in stream) {
          if (!isTurnCurrent()) break;
          replyText += delta;
          liveReply.value = replyText;
          final now = DateTime.now().millisecondsSinceEpoch;
          if (savedChars == 0 || (replyText.length - savedChars) >= 96 || (now - lastSaveMs) >= 750) {
            final nextSeq = store.saveLocalChatTurnProgress(
              turnId: turnId,
              requestId: requestId,
              expectedSeq: journalSeq,
              reply: replyText,
              nowMs: now,
            );
            if (nextSeq != null) {
              journalSeq = nextSeq;
              savedChars = replyText.length;
              lastSaveMs = now;
            }
          }
        }
        if (!isTurnCurrent()) break;
        final msg = finalMsg;
        if (msg == null || msg.calls.isEmpty) {
          if (replyText.isNotEmpty) {
            // Strip media from persisted in-memory history so next turn stays text-only & KV-clean.
            if (attachment != null && historySnapshotLen < _history.length) {
              _history[historySnapshotLen] = {'role': 'user', 'content': userDisplay};
            }
            _history.add({'role': 'assistant', 'content': replyText});
          }
          store.completeLocalChatTurn(
            turnId: turnId,
            requestId: requestId,
            expectedSeq: journalSeq,
            reply: replyText,
          );
          break;
        }
        _history.add(msg.toRequest());
        final toolResults = <Map<String, Object?>>[];
        for (final call in msg.calls) {
          if (!isTurnCurrent()) break;
          final callSig = '${call.name}:${jsonEncode(call.input)}';
          if (!seenCalls.add(callSig)) {
            toolResults.add({
              'type': 'tool_result',
              'tool_use_id': call.id,
              'content': '{"ok":false,"code":"duplicate_tool_call","message":"本轮已执行过相同工具调用，未重复执行。"}',
              'is_error': true,
            });
            continue;
          }
          anyToolDispatched = true;
          final pendingSeq = store.updateLocalChatTurnToolState(
            turnId: turnId,
            requestId: requestId,
            expectedSeq: journalSeq,
            toolState: 'pending',
          );
          if (pendingSeq != null) journalSeq = pendingSeq;

          final binding = tools.where((t) => t.definition.name == call.name).firstOrNull;
          final result = binding == null
              ? const CompanionAgentToolResult(content: '{"ok":false,"error":"unknown_tool"}', isError: true)
              : await binding.execute(call);

          final returnedSeq = store.updateLocalChatTurnToolState(
            turnId: turnId,
            requestId: requestId,
            expectedSeq: journalSeq,
            toolState: 'returned',
          );
          if (returnedSeq != null) journalSeq = returnedSeq;

          toolResults.add({
            'type': 'tool_result',
            'tool_use_id': call.id,
            'content': FamilyContextHarness.truncateToolResult(result.content),
            if (result.isError) 'is_error': true,
          });
        }
        if (!isTurnCurrent()) break;
        _history.add({'role': 'user', 'content': toolResults});
      }
    } catch (error) {
      // Roll back incomplete model history for this turn, keep partial display & journal failure.
      if (_history.length > historySnapshotLen) {
        _history.removeRange(historySnapshotLen, _history.length);
      }
      store.finalizeFailedLocalChatTurn(
        turnId: turnId,
        requestId: requestId,
        expectedSeq: journalSeq,
        status: 'failed',
        reply: replyText,
      );
      if (isTurnCurrent()) {
        if (replyText.isEmpty && !anyToolDispatched) {
          _input.text = text;
          _lastEmptyFailedTurnId = turnId;
        }
        final controlled = _formatControlledLocalError(error, toolMayHaveRun: anyToolDispatched);
        liveReply.value = replyText.isEmpty ? controlled : '$replyText\n\n$controlled';
      }
    } finally {
      client.close();
      if (isTurnCurrent()) setState(() => _busy = false);
      if (isTurnCurrent()) _scrollToBottom();
    }
  }

  Future<void> _handleWeatherTurn({
    required FamilyIdentity identity,
    required String text,
    required WeatherQueryIntent intent,
    required FamilyCloudPermissions cloudPerms,
    required String apiKey,
  }) async {
    final turnNum = ++_turnCounter;
    bool isTurnCurrent() =>
        mounted &&
        _turnCounter == turnNum &&
        identical(ref.read(familyIdentityProvider), identity);

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final userMsgId = 'u_${nowMs}_$turnNum';
    final assistantMsgId = 'a_${nowMs}_$turnNum';
    final liveReply = ValueNotifier<String>('');
    _liveNotifiers.add(liveReply);

    _input.clear();
    _invalidateDraftRevision();
    setState(() {
      _busy = true;
      _feed.add(_FeedEntry(id: userMsgId, role: 'user', text: text));
      _feed.add(_FeedEntry(
        id: assistantMsgId,
        role: 'assistant',
        text: '',
        liveText: liveReply,
        badge: _t('实时天气查证', 'Live weather lookup'),
      ));
    });
    _scrollToBottom();

    final client = _newHttpClient();
    try {
      final answer = await FamilyWeatherService.lookup(
        intent: intent,
        isOnline: true,
        hasApiKey: apiKey.isNotEmpty,
        allowDelegate: cloudPerms.allowDelegate,
        allowWebLookup: cloudPerms.allowWebLookup,
        search: (query) async {
          final livePerms = ref.read(familyCloudPermissionsProvider);
          if (!isTurnCurrent() || !livePerms.allowDelegate || !livePerms.allowWebLookup) {
            throw StateError('permission_revoked');
          }
          final delegate = DeepSeekDelegate(apiKey: apiKey, httpClient: client);
          return delegate.searchWeb(query: query, count: 5);
        },
      );
      if (!isTurnCurrent()) return;
      final livePerms = ref.read(familyCloudPermissionsProvider);
      if (!intent.needsCityClarification &&
          apiKey.isNotEmpty &&
          cloudPerms.allowDelegate &&
          cloudPerms.allowWebLookup &&
          (!livePerms.allowDelegate || !livePerms.allowWebLookup)) {
        // Permission was revoked while in-flight: drop late result.
        liveReply.value = _t('联网查证权限已撤回，已丢弃本次结果。', 'Web lookup permission revoked.');
        return;
      }
      liveReply.value = answer;
    } finally {
      client.close();
      if (isTurnCurrent()) setState(() => _busy = false);
      if (isTurnCurrent()) _scrollToBottom();
    }
  }

  /// Section 1: One-shot cloud delegation captured with `(identity, draftRevision, query)`.
  /// Double-checks authorization on tap AND right before HTTP; single dispatch per confirmation;
  /// never sends local history, tool results, KB recall, or media attachments.
  Future<void> _delegateOnceToCloud(_PendingDelegation pending) async {
    if (_busy || pending.dispatched) return;
    final currentIdentity = ref.read(familyIdentityProvider);
    final livePerms = ref.read(familyCloudPermissionsProvider);
    final liveKey = ref.read(settingsProvider).apiKey.trim();

    bool confirmationStillValid() {
      if (!mounted) return false;
      if (!identical(ref.read(familyIdentityProvider), pending.identity)) return false;
      if (_draftRevision != pending.draftRevision) return false;
      if (_input.text.trim() != pending.query) return false;
      if (_attachment != null) return false;
      if (_permEpoch != pending.permEpoch) return false;
      final p = ref.read(familyCloudPermissionsProvider);
      final k = ref.read(settingsProvider).apiKey.trim();
      return p.allowDelegate && k.isNotEmpty && k == pending.apiKey;
    }

    if (!confirmationStillValid() || !identical(currentIdentity, pending.identity) || !livePerms.allowDelegate || liveKey.isEmpty) {
      showBriefNotice(context, _t('草稿、身份或云端权限已变更，请重新发送后再确认委派。', 'Draft, identity, or permission changed. Please re-confirm.'));
      return;
    }

    pending.dispatched = true;
    final turnNum = ++_turnCounter;
    bool isTurnCurrent() =>
        mounted &&
        _turnCounter == turnNum &&
        identical(ref.read(familyIdentityProvider), pending.identity);

    final liveReply = ValueNotifier<String>('');
    _liveNotifiers.add(liveReply);
    final assistantMsgId = 'del_${DateTime.now().millisecondsSinceEpoch}_$turnNum';
    setState(() {
      _busy = true;
      _feed.add(_FeedEntry(
        id: assistantMsgId,
        role: 'assistant',
        text: '',
        liveText: liveReply,
        badge: _t('DeepSeek 单次委派（不含本机记忆）', 'DeepSeek one-off delegate (no local KB)'),
      ));
    });
    _scrollToBottom();

    final client = _newHttpClient();
    try {
      // Second check right before issuing HTTP.
      final preHttpPerms = ref.read(familyCloudPermissionsProvider);
      final preHttpKey = ref.read(settingsProvider).apiKey.trim();
      if (!isTurnCurrent() || !preHttpPerms.allowDelegate || preHttpKey != pending.apiKey || _permEpoch != pending.permEpoch) {
        liveReply.value = _t('云端权限或密钥已变化，已取消发送（原草稿已保留）。', 'Permission or key changed; cancelled.');
        return;
      }
      final delegate = DeepSeekDelegate(apiKey: preHttpKey, httpClient: client);
      final answer = await delegate
          .askOnline(
            query: pending.query,
            needDeepThink: false,
            allowWebSearch: preHttpPerms.allowWebLookup,
          )
          .timeout(const Duration(seconds: 30));
      // Drop late reply if identity/permission changed while waiting.
      if (!isTurnCurrent() || !ref.read(familyCloudPermissionsProvider).allowDelegate || _permEpoch != pending.permEpoch) {
        return;
      }
      liveReply.value = answer.isEmpty ? _t('（空回复）', '(empty reply)') : answer;
      if (_input.text.trim() == pending.query) {
        _input.clear();
        _invalidateDraftRevision();
      }
    } catch (_) {
      if (isTurnCurrent()) {
        liveReply.value = _t('云端委派未完成，原草稿已保留，如需重发请重新确认。', 'Cloud delegation failed; draft preserved.');
      }
    } finally {
      client.close();
      if (isTurnCurrent()) setState(() => _busy = false);
      if (isTurnCurrent()) _scrollToBottom();
    }
  }

  String _formatControlledLocalError(Object error, {required bool toolMayHaveRun}) {
    final prefix = toolMayHaveRun
        ? _t('注意：本轮可能已执行过本地工具，请先核对记录结果再决定是否重试。', 'Note: a local tool may have run; check records before retrying.')
        : '';
    String reason;
    if (error is FamilyContextBudgetExceededException) {
      reason = _t('输入内容超出本机 32,000 上下文窗口，请缩短问题或开启新对话。', 'Context exceeds local 32,000 window.');
    } else if (error is CompanionLightError) {
      reason = switch (error.errorCode) {
        'model_busy' => _t('本机模型正忙，请等待当前任务结束后重试。', 'Local model is busy; wait for current task to finish.'),
        'memory_budget' || 'budget' => _t('设备可用内存不足，已保护性中止生成，请关闭后台应用后重试。', 'Insufficient available memory.'),
        'context_too_long' => _t('输入内容超出本机上下文上限，请缩短输入后重试。', 'Input exceeds local context limit.'),
        'cancelled' => _t('已取消本次生成。', 'Generation cancelled.'),
        'interrupted' => _t('生成在切后台或系统事件中被中断。', 'Generation interrupted.'),
        'tool_rejected' => _t('模型工具调用格式无效，已拦截未执行。', 'Tool call rejected.'),
        _ => _t('本机回复未完整结束，可重试或改用「记一笔」。', 'Local reply did not complete cleanly.'),
      };
    } else {
      reason = _t('本机回复未完成，可重试或改用「记一笔」。', 'Local reply failed.');
    }
    return prefix.isEmpty ? reason : '$prefix\n$reason';
  }

  Future<void> _triggerManualReload() async {
    if (_reloadingModel) return;
    setState(() => _reloadingModel = true);
    try {
      final res = await ref.read(mlxSlotArbiterProvider.notifier).reloadNow();
      if (!mounted) return;
      if (res['ok'] == true) {
        showBriefNotice(context, _t('Gemma 4 E2B 已加载就绪', 'Gemma 4 E2B loaded'));
      } else {
        showBriefNotice(context, _t('本机模型暂未就绪，请检查可用内存或权重状态', 'Local model could not be loaded'));
      }
    } finally {
      if (mounted) setState(() => _reloadingModel = false);
    }
  }

  Future<void> _openMediaSheet() async {
    final picked = await FamilyMediaSheet.show(
      context,
      onPickImage: () async => null,
      onRecordAudio: () async => null,
    );
    if (picked != null && mounted) {
      setState(() => _attachment = picked);
      _invalidateDraftRevision();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep slot arbiter and quiet NAS sync controller alive from the root screen.
    ref.watch(mlxSlotArbiterProvider);
    ref.watch(familySyncControllerProvider);

    final identity = ref.watch(familyIdentityProvider);
    final identityReady = identity.confirmed;
    if (_ownerIdentity == null) {
      _ownerIdentity = identity;
    } else if (!identical(_ownerIdentity, identity)) {
      _resetForIdentitySwitch(identity);
    }

    // Track permission / API key changes to invalidate any pending one-shot delegation & weather state.
    final cloudPerms = ref.watch(familyCloudPermissionsProvider);
    final apiKey = ref.watch(settingsProvider.select((s) => s.apiKey)).trim();
    if (_lastAllowDelegate != null && _lastAllowDelegate != cloudPerms.allowDelegate) {
      _permEpoch += 1;
      if (!cloudPerms.allowDelegate || !cloudPerms.allowWebLookup) _weather.reset();
    }
    if (_lastApiKey != null && _lastApiKey != apiKey) {
      _permEpoch += 1;
    }
    _lastAllowDelegate = cloudPerms.allowDelegate;
    _lastApiKey = apiKey;

    final slim = ref.watch(slimModeProvider);
    final store = ref.watch(familyKbStoreProvider);

    final scope = _activeScope(identity.scopes);
    final showTavern = identityReady && !identity.preset.familySimpleMode && slim.showsMode(AppMode.tavern);

    final recentCards = (identityReady && _feed.isEmpty)
        ? store.listMemoryCards(deviceId: identity.deviceId, scopes: identity.scopes, limit: 6)
        : const <Map<String, Object?>>[];
    final recoverableTurns = identityReady && scope.isNotEmpty
        ? store.recoverableLocalChatTurns(
            deviceId: identity.deviceId,
            scope: scope,
            readScopes: identity.scopes,
            allowDelegate: cloudPerms.allowDelegate,
            allowWeb: cloudPerms.allowWebLookup,
          )
        : const <LocalChatTurnRecord>[];

    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Flexible(child: Text('FamilyPocket', overflow: TextOverflow.ellipsis)),
            const SizedBox(width: 8),
            ActionChip(
              key: const ValueKey('family-home-scope-chip'),
              label: Text(
                identityReady
                    ? _scopeLabel(scope)
                    : (identity.status == FamilyPresetLoadStatus.failed
                        ? _t('身份待确认', 'Identity error')
                        : _t('加载中', 'Loading')),
                style: const TextStyle(fontSize: 12),
              ),
              visualDensity: VisualDensity.compact,
              onPressed: (!identityReady || identity.scopes.length <= 1)
                  ? null
                  : () {
                      final idx = identity.scopes.indexOf(scope);
                      setState(() => _selectedScope = identity.scopes[(idx + 1) % identity.scopes.length]);
                    },
            ),
          ],
        ),
        actions: [
          if (showTavern)
            TextButton.icon(
              key: const ValueKey('family-home-open-tavern'),
              icon: const Icon(AppIcons.tavern, size: 18),
              label: Text(_t('酒馆', 'Tavern')),
              onPressed: () {
                ref.read(currentAppModeProvider.notifier).setCurrent(AppMode.tavern);
                unawaited(
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => appModePage(AppMode.tavern)),
                  ),
                );
              },
            ),
          IconButton(
            key: const ValueKey('family-home-open-models'),
            icon: const Icon(AppIcons.fetchModels),
            tooltip: _t('模型与家庭知识库', 'Models & Family KB'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage()),
            ),
          ),
          IconButton(
            key: const ValueKey('family-home-open-settings'),
            icon: const Icon(AppIcons.more),
            tooltip: _t('设置', 'Settings'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Isolated Consumer so model download progress updates NEVER rebuild the composer TextField!
            _GemmaModelStatusBar(
              reloading: _reloadingModel,
              onReload: _triggerManualReload,
            ),

            // Recoverable interrupted/pending local turns (view / restore draft / discard only)
            if (recoverableTurns.isNotEmpty)
              Container(
                key: const ValueKey('family-home-recovery-banner'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _t(
                          '发现 ${recoverableTurns.length} 条上次未完成的本机对话（不会自动重放工具或联网）',
                          '${recoverableTurns.length} interrupted local turn(s) found',
                        ),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('family-home-recovery-restore'),
                      onPressed: () {
                        final rec = recoverableTurns.first;
                        _input.text = rec.question;
                        store.discardLocalChatTurn(rec.turnId, deviceId: identity.deviceId);
                        setState(() {});
                      },
                      child: Text(_t('恢复草稿', 'Restore draft')),
                    ),
                    TextButton(
                      key: const ValueKey('family-home-recovery-discard'),
                      onPressed: () {
                        store.discardLocalChatTurn(recoverableTurns.first.turnId, deviceId: identity.deviceId);
                        setState(() {});
                      },
                      child: Text(_t('丢弃', 'Discard')),
                    ),
                  ],
                ),
              ),

            // Feed or Recent Local Cards
            Expanded(
              child: !identityReady
                  ? Center(
                      key: const ValueKey('family-home-identity-placeholder'),
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          identity.status == FamilyPresetLoadStatus.failed
                              ? _t('成员身份读取失败，请先在右上角「模型与家庭知识库」中重新选择成员。', 'Failed to load member identity. Please select a member in settings.')
                              : _t('正在确认当前成员身份…', 'Confirming member identity…'),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : _feed.isEmpty
                  ? ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        Text(
                          _t('日常助手 · 独立运行', 'Daily Assistant · Standalone'),
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _t(
                            '无需 NAS 或云端 Key，输入内容即可点「记一笔」存入本机，或点「查记录」即时检索。',
                            'No NAS or cloud key required. Type below to Save Note locally or Search records immediately.',
                          ),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        if (recentCards.isNotEmpty) ...[
                          const SizedBox(height: 16),
                          Text(
                            _t('最近记忆卡', 'Recent memory cards'),
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          const SizedBox(height: 8),
                          for (final c in recentCards)
                            Card(
                              child: ListTile(
                                title: Text(c['body_text']?.toString() ?? c['title']?.toString() ?? ''),
                                subtitle: Text(_scopeLabel(c['scope']?.toString() ?? '')),
                                trailing: IconButton(
                                  icon: const Icon(AppIcons.delete, size: 18),
                                  tooltip: _t('归档', 'Archive'),
                                  onPressed: () => _archiveCard(
                                    c['card_id']?.toString() ?? '',
                                    c['scope']?.toString() ?? scope,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ],
                    )
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.all(12),
                      itemCount: _feed.length,
                      itemBuilder: (context, index) {
                        final entry = _feed[index];
                        final isUser = entry.role == 'user';
                        return Align(
                          alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
                          child: Card(
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (entry.badge != null)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 4),
                                      child: Text(
                                        entry.badge!,
                                        style: Theme.of(context).textTheme.labelSmall,
                                      ),
                                    ),
                                  if (entry.liveText != null)
                                    ValueListenableBuilder<String>(
                                      valueListenable: entry.liveText!,
                                      builder: (_, val, _) => SelectableText(val.isEmpty ? '…' : val),
                                    )
                                  else
                                    SelectableText(entry.text.isEmpty ? '…' : entry.text),
                                  if (entry.cardId != null && entry.cardScope != null)
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton(
                                        onPressed: () => _archiveCard(entry.cardId!, entry.cardScope!),
                                        child: Text(_t('撤销', 'Undo')),
                                      ),
                                    ),
                                  if (entry.delegation != null)
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        key: const ValueKey('family-home-delegate-once'),
                                        icon: const Icon(AppIcons.askAi, size: 16),
                                        onPressed: (_busy || entry.delegation!.dispatched)
                                            ? null
                                            : () => unawaited(_delegateOnceToCloud(entry.delegation!)),
                                        label: Text(_t('仅本次委派 DeepSeek', 'Delegate Once to DeepSeek')),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // Composer bar: explicit 记一笔 / 查记录 / 附件 / 发送
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_attachment != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          InputChip(
                            label: Text(_attachment!.persistencePlaceholder),
                            onDeleted: () {
                              setState(() => _attachment = null);
                              _invalidateDraftRevision();
                            },
                          ),
                        ],
                      ),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('family-home-quick-note'),
                        icon: const Icon(AppIcons.add, size: 16),
                        label: Text(_t('记一笔', 'Save Note')),
                        onPressed: identityReady ? _quickRecord : null,
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('family-home-quick-search'),
                        icon: const Icon(AppIcons.bookmark, size: 16),
                        label: Text(_t('查记录', 'Search')),
                        onPressed: identityReady ? _quickSearch : null,
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('family-home-media-attach'),
                        icon: const Icon(Icons.photo_outlined, size: 16),
                        label: Text(_t('图文/语音', 'Media')),
                        onPressed: identityReady ? () => unawaited(_openMediaSheet()) : null,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('family-home-input'),
                          controller: _input,
                          enabled: identityReady,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onSubmitted: identityReady ? (_) => unawaited(_sendToAssistant()) : null,
                          decoration: InputDecoration(
                            hintText: _t('记一下：蓝色雨伞在玄关第二格，或直接提问…', 'Type a note, search term, or question…'),
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        key: const ValueKey('family-home-send'),
                        icon: _busy
                            ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(AppIcons.send),
                        onPressed: (!identityReady || _busy) ? null : () => unawaited(_sendToAssistant()),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GemmaModelStatusBar extends ConsumerWidget {
  const _GemmaModelStatusBar({
    required this.reloading,
    required this.onReload,
  });

  final bool reloading;
  final Future<void> Function() onReload;

  static String _t(String zh, String en) => AppLocale.isChinese ? zh : en;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mlxStatus = ref.watch(familyMlxStatusProvider).asData?.value;
    final gemmaReady = ref.watch(familyGemma4ModelReadyProvider);
    final gemmaDownload = ref.watch(familyModelDownloadProvider.select((m) => m[mlxGemma4E2bModelId]));
    final apiKey = ref.watch(settingsProvider.select((s) => s.apiKey));
    final cs = Theme.of(context).colorScheme;

    late final String label;
    late final Color tone;
    VoidCallback? action;
    String? actionLabel;

    if (gemmaDownload?.status == FamilyModelDownloadStatus.downloading) {
      final pct = gemmaDownload!.fraction != null ? '${(gemmaDownload.fraction! * 100).floor()}%' : '…';
      label = _t('正在下载 Gemma 4 E2B ($pct) · 仍可记一笔/查记录', 'Downloading Gemma 4 E2B ($pct)');
      tone = cs.primary;
    } else if (gemmaDownload?.status == FamilyModelDownloadStatus.paused) {
      final pct = gemmaDownload!.fraction != null ? '${(gemmaDownload.fraction! * 100).floor()}%' : '…';
      label = _t('Gemma 4 E2B 下载已暂停 ($pct)', 'Gemma 4 E2B download paused ($pct)');
      tone = cs.secondary;
      action = () => unawaited(ref.read(familyModelDownloadProvider.notifier).download(mlxGemma4E2bModelId));
      actionLabel = _t('继续下载', 'Resume');
    } else if (mlxStatus == null || !mlxStatus.inferenceWired) {
      label = apiKey.trim().isNotEmpty
          ? _t('本构建未启用端侧推理 · 已配置 DeepSeek Key', 'On-device runtime not linked · DeepSeek key set')
          : _t('本机独立运行 · 本构建未启用端侧推理（可离线记事/查记录）', 'Standalone mode · Offline notes & search ready');
      tone = cs.secondary;
      action = () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage()));
      actionLabel = _t('模型与设置', 'Models');
    } else if (mlxStatus.safeModeTripped == mlxGemma4E2bSlot) {
      label = _t('Gemma 4 E2B 上次加载异常已保护暂停 · 可手动重试', 'Gemma 4 E2B safe-mode paused · Manual retry available');
      tone = cs.error;
      action = reloading ? null : () => unawaited(onReload());
      actionLabel = reloading ? _t('加载中…', 'Loading…') : _t('重试加载', 'Retry');
    } else if (mlxStatus.thermalLevel == 'critical') {
      label = _t('机身过热已暂停端侧推理 · 仍可记一笔/查记录', 'Thermal pause · Offline notes & search still work');
      tone = cs.error;
    } else if (!gemmaReady) {
      label = _t('Gemma 4 E2B 未下载 · 可先离线记一笔/查记录', 'Gemma 4 E2B not downloaded · Notes & search ready');
      tone = cs.secondary;
      action = () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage()));
      actionLabel = _t('下载模型', 'Download');
    } else if (mlxStatus.activeBrainSlot != mlxGemma4E2bSlot) {
      label = _t('Gemma 4 E2B 已安装待加载', 'Gemma 4 E2B installed · Ready to load');
      tone = cs.primary;
      action = reloading ? null : () => unawaited(onReload());
      actionLabel = reloading ? _t('加载中…', 'Loading…') : _t('立即加载', 'Load');
    } else {
      label = _t('端侧 Gemma 4 E2B 已就绪（32K 离线可用）', 'On-device Gemma 4 E2B ready (32K offline)');
      tone = Colors.green.shade700;
    }

    return Container(
      key: const ValueKey('family-home-status-bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      color: tone.withValues(alpha: 0.1),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: tone, fontWeight: FontWeight.w500),
            ),
          ),
          if (action != null && actionLabel != null)
            TextButton(
              key: const ValueKey('family-home-status-action'),
              onPressed: action,
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              child: Text(actionLabel),
            ),
        ],
      ),
    );
  }
}
