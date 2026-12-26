import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show isRealMemoryScope;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../state/settings_state.dart';
import 'family_cloud_permissions.dart';
import 'family_kb_store.dart';
import 'family_providers.dart';

/// On-phone standalone distiller (Architecture v3.0 Pillar B.2 & Issue #11 Track B).
/// Distills pending `raw_events` (`local_distilled = 0`) grouped strictly by scope
/// into local `memory_cards` and `lexicon_entries` via active local MLX loopback or
/// explicitly authorized cloud DeepSeek, enforcing per-event `event_id` + scope +
/// verbatim-quote validation before writing through.
class LocalKbDistiller {
  LocalKbDistiller({
    required this.store,
    required this.deviceId,
    required this.allowedScopes,
    required this.endpointUri,
    required this.apiKey,
    required this.model,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  static const _httpTimeout = Duration(seconds: 45);

  final FamilyKbStore store;
  final String deviceId;
  final List<String> allowedScopes;
  final Uri endpointUri;
  final String apiKey;
  final String model;
  final http.Client _http;
  final bool _ownsClient;

  void close() {
    if (_ownsClient) _http.close();
  }

  /// Distills up to 30 pending `raw_events` per allowed scope locally and returns
  /// the number of materialized memory cards. Failed scope batches remain
  /// `local_distilled = 0` so they are retried on the next run.
  Future<int> distillPendingLocally() async {
    if (apiKey.isEmpty) return 0;
    var totalSaved = 0;

    for (final batchScope in allowedScopes) {
      if (!isRealMemoryScope(batchScope)) continue;
      final pending = store.pendingLocalDistillEvents(
        deviceId: deviceId,
        scope: batchScope,
        limit: 30,
      );
      if (pending.isEmpty) continue;

      final eventsById = <String, String>{
        for (final e in pending)
          if (e['event_id'] is String) e['event_id']! as String: (e['payload_json'] as String?) ?? '',
      };

      final resp = await _http
          .post(
            endpointUri,
            headers: {
              'Content-Type': 'application/json',
              'x-api-key': apiKey,
              'anthropic-version': '2023-06-01',
            },
            body: jsonEncode({
              'model': model,
              'max_tokens': 2048,
              'stream': false,
              'system':
                  'You are the FamilyPocket on-device 09s memory distiller for scope "$batchScope". '
                  'Return strictly JSON matching {"cards":[...],"lexicon":[...]}. '
                  'Every card MUST have scope "$batchScope", kind (fact|preference|episode), '
                  'title, body_text, keywords (string[]), and evidence: [{"event_id":"...","quote":"..."}] '
                  'where event_id is from the input batch and quote is an EXACT verbatim substring of that event.',
              'messages': [
                {'role': 'user', 'content': jsonEncode(pending)},
              ],
            }),
          )
          .timeout(_httpTimeout);

      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw StateError('local distill failed for $batchScope: HTTP ${resp.statusCode}');
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map) continue;
      final content = (decoded['content'] as List<Object?>? ?? const []).whereType<Map>();
      final rawText = content
          .where((b) => b['type'] == 'text' && b['text'] is String)
          .map((b) => b['text']! as String)
          .join()
          .trim();
      final cleaned = rawText
          .replaceFirst(RegExp(r'^```(?:json)?\s*'), '')
          .replaceFirst(RegExp(r'\s*```$'), '')
          .trim();
      if (cleaned.isEmpty) continue;

      final parsed = jsonDecode(cleaned);
      if (parsed is! Map) continue;

      final rawCards = (parsed['cards'] as List<Object?>? ?? const []).whereType<Map>();
      for (final raw in rawCards) {
        final scope = (raw['scope'] as String?)?.trim() ?? '';
        // Strictly enforce batch scope so private/shared scopes can never cross-pollinate.
        if (scope != batchScope || !isRealMemoryScope(scope) || !allowedScopes.contains(scope)) continue;
        final title = (raw['title'] as String?)?.trim() ?? '';
        final bodyText = (raw['body_text'] as String?)?.trim() ?? '';
        if (title.isEmpty || bodyText.isEmpty) continue;
        final rawEvidence = (raw['evidence'] as List<Object?>? ?? const []).whereType<Map>().toList();
        if (!_hasValidVerbatimEvidence(rawEvidence, eventsById)) continue;

        final kind = (raw['kind'] as String?)?.trim();
        final keywords = (raw['keywords'] as List<Object?>? ?? const [])
            .whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        store.saveLocalMemoryCard(
          deviceId: deviceId,
          cardId: raw['card_id'] as String?,
          scope: scope,
          kind: (kind != null && kind.isNotEmpty) ? kind : 'fact',
          title: title,
          bodyText: bodyText,
          keywords: keywords,
          evidence: [for (final ev in rawEvidence) Map<String, Object?>.from(ev)],
          pinned: raw['pinned'] == true || raw['pinned'] == 1,
          expiresAtMs: (raw['expires_at_ms'] as num?)?.toInt(),
        );
        totalSaved++;
      }

      final rawLex = (parsed['lexicon'] as List<Object?>? ?? const []).whereType<Map>();
      for (final raw in rawLex) {
        final term = (raw['term'] as String?)?.trim() ?? '';
        final pinyin = (raw['pinyin_norm'] as String?)?.trim() ?? '';
        if (term.isEmpty || pinyin.isEmpty) continue;
        final scope = (raw['scope'] as String?)?.trim() ?? '';
        // Never silently coerce an unauthorized or cross-scope lexicon term to real:family.
        if (scope != batchScope || !allowedScopes.contains(scope)) continue;
        store.saveLocalLexiconEntry(
          deviceId: deviceId,
          term: term,
          pinyinNorm: pinyin,
          scope: scope,
          category: (raw['category'] as String?)?.trim().isNotEmpty == true ? (raw['category']! as String).trim() : 'custom',
          wrongAliases: (raw['wrong_aliases'] as List<Object?>? ?? const []).whereType<String>().toList(),
        );
      }

      store.markLocalDistilledSeqs(
        deviceId,
        pending.map((e) => (e['seq'] as num).toInt()),
      );
    }

    return totalSaved;
  }

  /// Strict 09s verification: every evidence entry must name an event_id from the
  /// current scope batch and quote an exact verbatim substring of that event.
  static bool _hasValidVerbatimEvidence(
    List<Map<dynamic, dynamic>> evidence,
    Map<String, String> eventsById,
  ) {
    if (evidence.isEmpty) return false;
    for (final ev in evidence) {
      final quote = (ev['quote'] as String?)?.trim() ?? '';
      final eventId = (ev['event_id'] as String?)?.trim() ?? '';
      if (quote.isEmpty || eventId.isEmpty) return false;
      final src = eventsById[eventId];
      if (src == null) return false;
      if (!_payloadContainsQuote(src, quote)) return false;
    }
    return true;
  }

  static bool _payloadContainsQuote(String payloadJson, String quote) {
    if (payloadJson.contains(quote)) return true;
    try {
      final decoded = jsonDecode(payloadJson);
      return _jsonContains(decoded, quote);
    } catch (_) {
      return false;
    }
  }

  static bool _jsonContains(Object? value, String quote) {
    if (value is String) return value.contains(quote);
    if (value is Map) return value.values.any((v) => _jsonContains(v, quote));
    if (value is List) return value.any((v) => _jsonContains(v, quote));
    return false;
  }
}

final localKbDistillerProvider = Provider<LocalKbDistiller>((ref) {
  final store = ref.watch(familyKbStoreProvider);
  final preset = ref.watch(familyDevicePresetProvider);
  final localMind = ref.watch(familyLocalMindProvider);
  final settings = ref.watch(settingsProvider);
  final cloudPerms = ref.watch(familyCloudPermissionsProvider);

  final useLocal = localMind != null;
  final endpointUri = useLocal
      ? Uri.parse('${localMind.baseUrl}/v1/messages')
      : Uri.parse('https://api.deepseek.com/anthropic/v1/messages');
  // Never upload local notes to cloud DeepSeek unless explicitly authorized.
  final apiKey = useLocal
      ? localMind.apiKey
      : (cloudPerms.allowLocalDistill ? settings.apiKey.trim() : '');
  final model = useLocal ? localMind.model : 'deepseek-flash';

  final distiller = LocalKbDistiller(
    store: store,
    deviceId: preset.deviceId,
    allowedScopes: preset.scopes,
    endpointUri: endpointUri,
    apiKey: apiKey,
    model: model,
  );
  ref.onDispose(distiller.close);
  return distiller;
});
