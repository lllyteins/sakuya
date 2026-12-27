import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show isRealMemoryScope;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import 'family_kb_store.dart';
import 'family_providers.dart';

/// On-phone standalone distiller (Issue #11 R5 §2.3).
/// Distills pending `raw_events` (`local_distilled = 0`) grouped strictly by scope
/// using ONLY the ready local Gemma runtime — never falls back to cloud APIs.
/// Commits derived cards, FTS, lexicon entries, and completion flags atomically
/// via [FamilyKbStore.commitLocalDistillation] keyed by `(device_id, event_id, scope)`.
class LocalKbDistiller {
  LocalKbDistiller({
    required this.store,
    required this.deviceId,
    required this.allowedScopes,
    required this.endpointUri,
    required this.apiKey,
    required this.model,
    bool Function()? isCurrent,
    http.Client? httpClient,
  }) : _isCurrent = isCurrent ?? (() => true),
       _http = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  static const _httpTimeout = Duration(seconds: 45);

  final FamilyKbStore store;
  final String deviceId;
  final List<String> allowedScopes;
  final Uri? endpointUri;
  final String apiKey;
  final String model;
  final bool Function() _isCurrent;
  final http.Client _http;
  final bool _ownsClient;

  void close() {
    if (_ownsClient) _http.close();
  }

  /// Distills up to 30 pending `raw_events` per authorized scope locally using ready
  /// local Gemma and returns the number of materialized memory cards.
  Future<int> distillPendingLocally() async {
    final uri = endpointUri;
    if (uri == null || apiKey.isEmpty || deviceId.isEmpty || !_isCurrent()) return 0;
    final authorized = FamilyKbStore.authorizedScopesForDevice(
      deviceId,
      allowedScopes: allowedScopes,
    );
    var totalSaved = 0;

    for (final batchScope in authorized) {
      if (!_isCurrent()) break;
      if (!isRealMemoryScope(batchScope)) continue;
      final pending = store.pendingLocalDistillEvents(
        deviceId: deviceId,
        scope: batchScope,
        limit: 30,
      );
      if (pending.isEmpty) continue;

      final pendingEventIds = [
        for (final e in pending)
          if (e['event_id'] is String) e['event_id']! as String,
      ];
      if (pendingEventIds.isEmpty) continue;

      final resp = await _http
          .post(
            uri,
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
                  'Every card and lexicon entry MUST have scope "$batchScope" and evidence: [{"event_id":"...","quote":"..."}] '
                  'where event_id is from the input batch and quote is an EXACT verbatim substring of that event.',
              'messages': [
                {'role': 'user', 'content': jsonEncode(pending)},
              ],
            }),
          )
          .timeout(_httpTimeout);

      if (!_isCurrent()) break;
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

      final rawCards = (parsed['cards'] as List<Object?>? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, Object?>.from(e))
          .toList();
      final rawLex = (parsed['lexicon'] as List<Object?>? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, Object?>.from(e))
          .toList();

      totalSaved += store.commitLocalDistillation(
        deviceId: deviceId,
        scope: batchScope,
        allowedScopes: authorized,
        pendingEventIds: pendingEventIds,
        cards: rawCards,
        lexicon: rawLex,
        isCurrent: _isCurrent,
      );
    }

    return totalSaved;
  }
}

final localKbDistillerProvider = Provider<LocalKbDistiller>((ref) {
  final store = ref.watch(familyKbStoreProvider);
  final identity = ref.watch(familyIdentityProvider);
  final localMind = ref.watch(familyLocalMindProvider);

  // Local distillation uses ONLY ready on-device Gemma; when unavailable, leave events pending.
  final readyLocal = identity.confirmed && localMind != null;
  final endpointUri = readyLocal ? Uri.parse('${localMind.baseUrl}/v1/messages') : null;
  final apiKey = readyLocal ? localMind.apiKey : '';
  final model = readyLocal ? localMind.model : 'gemma4_e2b';

  final distiller = LocalKbDistiller(
    store: store,
    deviceId: identity.deviceId,
    allowedScopes: identity.scopes,
    endpointUri: endpointUri,
    apiKey: apiKey,
    model: model,
    isCurrent: () => ref.mounted && identical(ref.read(familyIdentityProvider), identity),
  );
  ref.onDispose(distiller.close);
  return distiller;
});
