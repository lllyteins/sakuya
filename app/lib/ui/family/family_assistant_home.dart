// Standalone-First FamilyPocket text home (Issue #11 Track A & B):
// Works out of the box with zero DSH host, zero Live2D companion ZIP, zero NAS,
// and zero DeepSeek API key. Provides deterministic offline "记一笔" / "查记录",
// scope switching, honest local model readiness status, one-tap Tavern switch
// (hidden in family simple mode), and local-first Qwen3.5-4B / optional DeepSeek chat.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../companion/companion_family_tools.dart';
import '../../companion/companion_light.dart';
import '../../family_kb/deepseek_delegate.dart';
import '../../family_kb/family_cloud_permissions.dart';
import '../../family_kb/family_model_download.dart';
import '../../family_kb/family_providers.dart';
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

class _FeedEntry {
  const _FeedEntry({
    required this.id,
    required this.role,
    required this.text,
    this.badge,
    this.cardId,
    this.cardScope,
    this.delegateQuery,
  });

  final String id;
  final String role; // 'user' | 'assistant' | 'note' | 'search' | 'system'
  final String text;
  final String? badge;
  final String? cardId;
  final String? cardScope;
  final String? delegateQuery;
}

class FamilyAssistantHome extends ConsumerStatefulWidget {
  const FamilyAssistantHome({super.key});

  @override
  ConsumerState<FamilyAssistantHome> createState() => _FamilyAssistantHomeState();
}

class _FamilyAssistantHomeState extends ConsumerState<FamilyAssistantHome> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _feed = <_FeedEntry>[];
  final _history = <Map<String, Object?>>[];
  String? _selectedScope;
  String? _ownerDeviceId;
  bool _busy = false;
  int _turnCounter = 0;
  int _identityEpoch = 0;
  int _recordSeq = 0;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  static String _t(String zh, String en) => AppLocale.isChinese ? zh : en;

  void _resetForIdentitySwitch(String nextDeviceId) {
    _ownerDeviceId = nextDeviceId;
    _identityEpoch += 1;
    _turnCounter += 1;
    _busy = false;
    _selectedScope = null;
    _feed.clear();
    _history.clear();
    _input.clear();
  }

  String _scopeLabel(String scope) => switch (scope) {
        'real:family' => _t('家庭共享', 'Family'),
        'real:husband' => _t('男主私域', 'Husband'),
        'real:wife' => _t('女主私域', 'Wife'),
        _ => scope,
      };

  String _activeScope(List<String> allowed) {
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

  /// Deterministic offline "记一笔" — zero model, zero API key, zero NAS required.
  void _quickRecord() {
    final text = _input.text.trim();
    if (text.isEmpty) {
      showBriefNotice(context, _t('请先输入要记录的内容', 'Enter a note first'));
      return;
    }
    final preset = ref.read(familyDevicePresetProvider);
    final scope = _activeScope(preset.scopes);
    final store = ref.read(familyKbStoreProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cleanText = text.replaceFirst(RegExp(r'^记一下[：:\s]*'), '').trim();
    final body = cleanText.isEmpty ? text : cleanText;
    final title = body.length > 24 ? body.substring(0, 24) : body;
    // R5a: Every explicit user tap gets a unique operation ID so `A -> undo -> re-record A`
    // in the same minute never collides on event_id and drops the re-record from NAS sync.
    _recordSeq += 1;
    final sourceId = 'op_${nowMs}_$_recordSeq';
    final cardId = store.saveLocalMemoryCard(
      deviceId: preset.deviceId,
      sourceId: sourceId,
      scope: scope,
      kind: 'fact',
      title: title,
      bodyText: body,
      evidence: [
        {'quote': body, 'source': 'quick_note'},
      ],
      nowMs: nowMs,
    );
    _input.clear();
    setState(() {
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
    final query = _input.text.trim();
    final preset = ref.read(familyDevicePresetProvider);
    final store = ref.read(familyKbStoreProvider);
    final hits = query.isEmpty
        ? store.listMemoryCards(scopes: preset.scopes, limit: 8)
        : store.searchCardsFts(query, scopes: preset.scopes, limit: 8);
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
    final preset = ref.read(familyDevicePresetProvider);
    if (!preset.scopes.contains(scope)) {
      showBriefNotice(context, _t('当前成员身份无权操作该分区记录', 'Current member cannot archive this scope'));
      return;
    }
    final archived = ref.read(familyKbStoreProvider).archiveLocalMemoryCard(
          deviceId: preset.deviceId,
          cardId: cardId,
          scope: scope,
        );
    if (!archived) return;
    setState(() {
      _feed.removeWhere((e) => e.cardId == cardId);
    });
    showBriefNotice(context, _t('已撤销并归档该记录', 'Record archived'));
  }

  Future<void> _sendToAssistant() async {
    final text = _input.text.trim();
    if (text.isEmpty || _busy) return;

    final preset = ref.read(familyDevicePresetProvider);
    final store = ref.read(familyKbStoreProvider);
    final settings = ref.read(settingsProvider);
    final cloudPerms = ref.read(familyCloudPermissionsProvider);
    final mlxStatus = ref.read(familyMlxStatusProvider).asData?.value;
    final localMind = ref.read(familyLocalMindProvider);

    CompanionMind? activeMind;
    if (localMind != null) {
      activeMind = localMind.effectiveForThermal(
        mlxStatus?.thermalLevel ?? 'nominal',
        deepSeekApiKey: settings.apiKey,
        allowCloudFallback: cloudPerms.allowThermalFallback,
      );
      if (activeMind.provider == 'mlx_local' && mlxStatus?.thermalLevel == 'critical') {
        activeMind = null;
      }
    }

    if (activeMind == null) {
      // R2.1: Normal send NEVER routes everyday chat or private KB recall to the cloud
      // when localMind is unavailable (no weights, loading, or evicted after critical thermal).
      // Keep draft intact and offer an explicit one-off minimal-input delegation button when authorized.
      final canDelegateOnce = cloudPerms.allowDelegate && settings.apiKey.trim().isNotEmpty;
      final hasKeyButDenied = !cloudPerms.allowDelegate && settings.apiKey.trim().isNotEmpty;
      setState(() {
        _feed.add(_FeedEntry(
          id: 'sys_${DateTime.now().millisecondsSinceEpoch}',
          role: 'system',
          text: mlxStatus?.thermalLevel == 'critical'
              ? _t(
                  '机身过热已暂停端侧推理。你可以点「记一笔」或「查记录」，或在设置中开启温控云端回退。',
                  'Device is too warm for on-device inference. You can still Save Note / Search, or allow thermal cloud fallback in settings.',
                )
              : canDelegateOnce
                  ? _t(
                      '端侧 Qwen3.5-4B 尚未就绪。普通发送不会自动上传本地记录；如需仅将当前这一句交给云端，请点击下方「仅本次委派 DeepSeek」。',
                      'On-device Qwen3.5-4B is not ready. Normal send never uploads local records; tap Delegate Once below to send only this prompt.',
                    )
                  : hasKeyButDenied
                      ? _t(
                          '端侧 Qwen3.5-4B 尚未就绪，且云端 DeepSeek 委派已关闭（不自动上传）。你可以点「记一笔」/「查记录」，或在「模型与知识库」中下载本机模型或开启云端委派。',
                          'On-device Qwen3.5-4B is not ready and cloud delegation is off. Use Save Note / Search, or enable cloud delegation in Models & KB.',
                        )
                      : _t(
                          '尚未就绪端侧 Qwen3.5-4B，也未开启云端 DeepSeek 委派。你可以直接点「记一笔」或「查记录」，或点右上角下载本机模型。',
                          'On-device Qwen3.5-4B is not ready and cloud delegation is off. Use Save Note / Search, or open Model Settings to download.',
                        ),
          badge: _t('离线就绪 · 未加载 AI 模型', 'Offline ready · No AI model loaded'),
          delegateQuery: canDelegateOnce ? text : null,
        ));
      });
      _scrollToBottom();
      return;
    }

    final turnId = ++_turnCounter;
    final turnEpoch = _identityEpoch;
    final turnDeviceId = preset.deviceId;
    final isCloudPrimary = activeMind.provider != 'mlx_local';
    final isThermalFallback = localMind != null && isCloudPrimary;
    final userMsgId = 'u_${DateTime.now().millisecondsSinceEpoch}_$turnId';
    final assistantMsgId = 'a_${DateTime.now().millisecondsSinceEpoch}_$turnId';
    final scope = _activeScope(preset.scopes);

    bool isTurnCurrent() =>
        mounted &&
        _turnCounter == turnId &&
        _identityEpoch == turnEpoch &&
        ref.read(familyDevicePresetProvider).deviceId == turnDeviceId;

    // Bounded local KB recall for everyday Q&A (at most 4 cards, <= 800 chars).
    final recalled = store.searchCardsFts(text, scopes: preset.scopes, limit: 4);
    final recallBuffer = StringBuffer();
    for (final c in recalled) {
      final line = '- [${c['scope']}] ${c['title']}: ${c['body_text']}\n';
      if (recallBuffer.length + line.length > 800) break;
      recallBuffer.write(line);
    }

    final systemPrompt = StringBuffer()
      ..writeln('你是 FamilyPocket 家庭日常助手，回答简洁直接、自然中文。')
      ..writeln('当前默认记事分区：$scope；允许访问分区：${preset.scopes.join(", ")}。')
      ..writeln('当用户让你记住某件事时，调用 family_kb_record；查询家庭记录时调用 family_kb_search。');
    if (recallBuffer.isNotEmpty) {
      systemPrompt
        ..writeln('以下为本机家庭知识库召回的相关记录（仅供参考与核对）：')
        ..write(recallBuffer);
    }

    _input.clear();
    setState(() {
      _busy = true;
      _feed.add(_FeedEntry(id: userMsgId, role: 'user', text: text));
      _feed.add(_FeedEntry(
        id: assistantMsgId,
        role: 'assistant',
        text: '',
        badge: activeMind!.provider == 'mlx_local'
            ? _t('端侧 Qwen3.5-4B', 'On-device Qwen3.5-4B')
            : 'DeepSeek',
      ));
    });
    _history.add({'role': 'user', 'content': text});
    _scrollToBottom();

    final tools = companionFamilyKbTools(
      store: store,
      preset: preset,
      defaultScope: scope,
      isCurrent: isTurnCurrent,
      queueMcp: ({required jobId, required toolName, required args}) =>
          ref.read(familyOutboxProvider.notifier).enqueue(jobId: jobId, toolName: toolName, args: args),
      onlineLookup: (query, {bool? deep}) async {
        final livePerms = ref.read(familyCloudPermissionsProvider);
        if (!livePerms.allowDelegate) {
          throw StateError(_t('当前未授权云端委派，可在「模型与知识库」中开启。', 'Cloud delegation is disabled in settings.'));
        }
        final delegate = ref.read(familyDeepSeekDelegateProvider);
        if (delegate == null) {
          throw StateError(_t('未配置 DeepSeek API Key，无法执行云端委派。', 'DeepSeek API key not configured.'));
        }
        return delegate.askOnline(
          query: query,
          needDeepThink: deep ?? false,
          allowWebSearch: livePerms.allowWebLookup,
        );
      },
    );

    final client = http.Client();
    try {
      var replyText = '';
      var rounds = 0;
      while (rounds < 3 && isTurnCurrent()) {
        if (isCloudPrimary) {
          final livePerms = ref.read(familyCloudPermissionsProvider);
          final permitted = isThermalFallback ? livePerms.allowThermalFallback : livePerms.allowDelegate;
          if (!permitted) {
            throw StateError(_t('云端权限已关闭，已停止后续请求。', 'Cloud permission disabled.'));
          }
        }
        rounds++;
        CompanionAgentMessage? finalMsg;
        final stream = streamCompanionAgentReply(
          client: client,
          mind: activeMind,
          system: systemPrompt.toString(),
          messages: List<Map<String, Object?>>.from(_history),
          tools: [for (final t in tools) t.definition],
          maxTokens: activeMind.provider == 'mlx_local' ? 300 : 800,
          onMessage: (m) => finalMsg = m,
        );
        await for (final delta in stream) {
          if (!isTurnCurrent()) break;
          replyText += delta;
          _updateFeedEntry(assistantMsgId, replyText);
        }
        if (!isTurnCurrent()) break;
        final msg = finalMsg;
        if (msg == null || msg.calls.isEmpty) {
          if (replyText.isNotEmpty) {
            _history.add({'role': 'assistant', 'content': replyText});
          }
          break;
        }
        _history.add(msg.toRequest());
        final toolResults = <Map<String, Object?>>[];
        for (final call in msg.calls) {
          if (!isTurnCurrent()) break;
          final binding = tools.where((t) => t.definition.name == call.name).firstOrNull;
          final result = binding == null
              ? CompanionAgentToolResult(content: '{"ok":false,"error":"unknown_tool"}', isError: true)
              : await binding.execute(call);
          toolResults.add({
            'type': 'tool_result',
            'tool_use_id': call.id,
            'content': result.content,
            if (result.isError) 'is_error': true,
          });
        }
        if (!isTurnCurrent()) break;
        _history.add({'role': 'user', 'content': toolResults});
      }
    } catch (error) {
      // Restore draft on failure when nothing was generated yet (only if still same identity/turn).
      if (isTurnCurrent()) {
        if (_feed.isNotEmpty && _feed.last.text.isEmpty) {
          _input.text = text;
        }
        _updateFeedEntry(
          assistantMsgId,
          _t('回复失败：$error（原问题已保留，可重试或改用「记一笔」）', 'Reply failed: $error'),
        );
      }
    } finally {
      client.close();
      if (isTurnCurrent()) setState(() => _busy = false);
      if (isTurnCurrent()) _scrollToBottom();
    }
  }

  /// R2.1: Explicit one-off cloud delegation triggered only by user tap.
  /// Sends ONLY [query] — never includes `_history`, local KB recall, or local side-effect tools.
  Future<void> _delegateOnceToCloud(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || _busy) return;
    final livePerms = ref.read(familyCloudPermissionsProvider);
    final apiKey = ref.read(settingsProvider).apiKey.trim();
    if (!livePerms.allowDelegate || apiKey.isEmpty) {
      showBriefNotice(context, _t('云端委派未开启或未配置 API Key', 'Cloud delegation disabled or API key missing'));
      return;
    }
    final preset = ref.read(familyDevicePresetProvider);
    final turnId = ++_turnCounter;
    final turnEpoch = _identityEpoch;
    final turnDeviceId = preset.deviceId;
    bool isTurnCurrent() =>
        mounted &&
        _turnCounter == turnId &&
        _identityEpoch == turnEpoch &&
        ref.read(familyDevicePresetProvider).deviceId == turnDeviceId;

    final assistantMsgId = 'del_${DateTime.now().millisecondsSinceEpoch}_$turnId';
    setState(() {
      _busy = true;
      _feed.add(_FeedEntry(
        id: assistantMsgId,
        role: 'assistant',
        text: '',
        badge: _t('DeepSeek 单次委派（不含本机记忆）', 'DeepSeek one-off delegate (no local KB)'),
      ));
    });
    _scrollToBottom();

    final client = http.Client();
    try {
      final delegate = DeepSeekDelegate(apiKey: apiKey, httpClient: client);
      final answer = await delegate.askOnline(
        query: trimmed,
        needDeepThink: false,
        allowWebSearch: livePerms.allowWebLookup,
      );
      if (!isTurnCurrent()) return;
      _updateFeedEntry(assistantMsgId, answer.isEmpty ? _t('（空回复）', '(empty reply)') : answer);
      if (_input.text.trim() == trimmed) {
        _input.clear();
      }
    } catch (error) {
      if (isTurnCurrent()) {
        _updateFeedEntry(assistantMsgId, _t('云端委派失败：$error', 'Cloud delegation failed: $error'));
      }
    } finally {
      client.close();
      if (isTurnCurrent()) setState(() => _busy = false);
      if (isTurnCurrent()) _scrollToBottom();
    }
  }

  void _updateFeedEntry(String id, String text) {
    final idx = _feed.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    setState(() {
      final prev = _feed[idx];
      _feed[idx] = _FeedEntry(
        id: prev.id,
        role: prev.role,
        text: text,
        badge: prev.badge,
        cardId: prev.cardId,
        cardScope: prev.cardScope,
      );
    });
  }

  ({String label, Color tone, VoidCallback? action, String? actionLabel}) _resolveModelBanner({
    required MlxStatus? mlxStatus,
    required bool qwenReady,
    required FamilyModelDownload? qwenDownload,
    required String apiKey,
    required BuildContext context,
  }) {
    final cs = Theme.of(context).colorScheme;
    if (qwenDownload?.status == FamilyModelDownloadStatus.downloading) {
      final pct = qwenDownload!.fraction != null ? '${(qwenDownload.fraction! * 100).floor()}%' : '…';
      return (
        label: _t('正在下载 Qwen3.5-4B ($pct) · 仍可记一笔/查记录', 'Downloading Qwen3.5-4B ($pct)'),
        tone: cs.primary,
        action: null,
        actionLabel: null,
      );
    }
    if (mlxStatus == null || !mlxStatus.inferenceWired) {
      return (
        label: apiKey.trim().isNotEmpty
            ? _t('本构建未启用端侧推理 · 已配置 DeepSeek Key', 'On-device MLX not linked · DeepSeek key set')
            : _t('本机独立运行 · 本构建未启用端侧推理（可离线记事/查记录）', 'Standalone mode · Offline notes & search ready'),
        tone: cs.secondary,
        action: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage())),
        actionLabel: _t('模型与设置', 'Models'),
      );
    }
    if (mlxStatus.safeModeTripped == 'qwen35_4b') {
      return (
        label: _t('Qwen3.5-4B 触发安全模式熔断 · 请前往校验或重下', 'Qwen3.5-4B tripped Safe Mode · Check weights'),
        tone: cs.error,
        action: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage())),
        actionLabel: _t('去处理', 'Manage'),
      );
    }
    if (mlxStatus.thermalLevel == 'critical') {
      return (
        label: _t('机身过热已暂停端侧推理 · 仍可记一笔/查记录', 'Thermal pause · Offline notes & search still work'),
        tone: cs.error,
        action: null,
        actionLabel: null,
      );
    }
    if (!qwenReady) {
      return (
        label: _t('Qwen3.5-4B 未下载 · 可先离线记一笔/查记录', 'Qwen3.5-4B not downloaded · Notes & search ready'),
        tone: cs.secondary,
        action: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FamilyPocketPage())),
        actionLabel: _t('下载模型', 'Download'),
      );
    }
    if (mlxStatus.activeBrainSlot != 'qwen35_4b') {
      return (
        label: _t('Qwen3.5-4B 已安装待加载', 'Qwen3.5-4B installed · Loading'),
        tone: cs.primary,
        action: () => unawaited(ref.read(mlxSlotArbiterProvider.notifier).reconcile()),
        actionLabel: _t('立即加载', 'Load'),
      );
    }
    return (
      label: _t('端侧 Qwen3.5-4B 已就绪（离线可用）', 'On-device Qwen3.5-4B ready (offline)'),
      tone: Colors.green.shade700,
      action: null,
      actionLabel: null,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Keep slot arbiter and quiet NAS sync controller alive from the root screen.
    ref.watch(mlxSlotArbiterProvider);
    ref.watch(familySyncControllerProvider);

    final preset = ref.watch(familyDevicePresetProvider);
    final presetStatus = ref.watch(familyDevicePresetStatusProvider);
    final identityReady = presetStatus == FamilyPresetLoadStatus.ready;
    if (identityReady) {
      if (_ownerDeviceId == null) {
        _ownerDeviceId = preset.deviceId;
      } else if (_ownerDeviceId != preset.deviceId) {
        _resetForIdentitySwitch(preset.deviceId);
      }
    } else if (_ownerDeviceId != null) {
      _resetForIdentitySwitch('');
      _ownerDeviceId = null;
    }
    final slim = ref.watch(slimModeProvider);
    final mlxStatus = ref.watch(familyMlxStatusProvider).asData?.value;
    final qwenReady = ref.watch(familyQwen35ModelReadyProvider);
    final downloads = ref.watch(familyModelDownloadProvider);
    final settings = ref.watch(settingsProvider);
    final store = ref.watch(familyKbStoreProvider);

    final scope = _activeScope(preset.scopes);
    final showTavern = identityReady && !preset.familySimpleMode && slim.showsMode(AppMode.tavern);
    final banner = _resolveModelBanner(
      mlxStatus: mlxStatus,
      qwenReady: qwenReady,
      qwenDownload: downloads[mlxQwen35ModelId],
      apiKey: settings.apiKey,
      context: context,
    );
    // R3.1: Never query or render any member's memory cards before persisted identity finishes loading.
    final recentCards = (identityReady && _feed.isEmpty)
        ? store.listMemoryCards(scopes: preset.scopes, limit: 6)
        : const <Map<String, Object?>>[];

    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('FamilyPocket'),
            const SizedBox(width: 8),
            ActionChip(
              key: const ValueKey('family-home-scope-chip'),
              label: Text(
                identityReady
                    ? _scopeLabel(scope)
                    : (presetStatus == FamilyPresetLoadStatus.failed ? _t('身份待确认', 'Identity error') : _t('加载中', 'Loading')),
                style: const TextStyle(fontSize: 12),
              ),
              visualDensity: VisualDensity.compact,
              onPressed: (!identityReady || preset.scopes.length <= 1)
                  ? null
                  : () {
                      final idx = preset.scopes.indexOf(scope);
                      setState(() => _selectedScope = preset.scopes[(idx + 1) % preset.scopes.length]);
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
            // Honest standalone + model readiness status bar
            Container(
              key: const ValueKey('family-home-status-bar'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              color: banner.tone.withValues(alpha: 0.1),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      banner.label,
                      style: TextStyle(fontSize: 12.5, color: banner.tone, fontWeight: FontWeight.w500),
                    ),
                  ),
                  if (banner.action != null && banner.actionLabel != null)
                    TextButton(
                      onPressed: banner.action,
                      style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                      child: Text(banner.actionLabel!),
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
                          presetStatus == FamilyPresetLoadStatus.failed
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
                                title: Text((c['body_text'] as String?) ?? (c['title'] as String?) ?? ''),
                                subtitle: Text(_scopeLabel((c['scope'] as String?) ?? '')),
                                trailing: IconButton(
                                  icon: const Icon(AppIcons.delete, size: 18),
                                  tooltip: _t('归档', 'Archive'),
                                  onPressed: () => _archiveCard(
                                    (c['card_id'] as String?) ?? '',
                                    (c['scope'] as String?) ?? scope,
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
                                  SelectableText(entry.text.isEmpty ? '…' : entry.text),
                                  if (entry.cardId != null && entry.cardScope != null)
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton(
                                        onPressed: () => _archiveCard(entry.cardId!, entry.cardScope!),
                                        child: Text(_t('撤销', 'Undo')),
                                      ),
                                    ),
                                  if (entry.delegateQuery != null)
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        key: const ValueKey('family-home-delegate-once'),
                                        icon: const Icon(AppIcons.askAi, size: 16),
                                        onPressed: _busy ? null : () => unawaited(_delegateOnceToCloud(entry.delegateQuery!)),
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

            // Composer bar: explicit 记一笔 / 查记录 / 发送
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('family-home-quick-note'),
                        icon: const Icon(AppIcons.add, size: 16),
                        label: Text(_t('记一笔', 'Save Note')),
                        onPressed: identityReady ? _quickRecord : null,
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        key: const ValueKey('family-home-quick-search'),
                        icon: const Icon(AppIcons.bookmark, size: 16),
                        label: Text(_t('查记录', 'Search')),
                        onPressed: identityReady ? _quickSearch : null,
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
