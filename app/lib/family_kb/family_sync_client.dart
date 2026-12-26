import 'dart:convert';

import 'package:http/http.dart' as http;

import '../network/endpoint_resolver.dart';
import 'family_kb_store.dart';

class FamilySyncReport {
  const FamilySyncReport({
    required this.ackedSeq,
    required this.pushedEvents,
    required this.pushedOutbox,
    required this.pulledCards,
    required this.pulledLexicon,
    required this.trimmedRawEvents,
    required this.kbRevision,
  });

  final int ackedSeq;
  final int pushedEvents;
  final int pushedOutbox;
  final int pulledCards;
  final int pulledLexicon;
  final int trimmedRawEvents;
  final int kbRevision;
}

/// Runs the 4-step `/family/v1/sync/*` catch-up cycle on home Wi-Fi or nightly BGProcessingTask.
class FamilySyncClient {
  FamilySyncClient({
    required this.store,
    required this.resolver,
    required this.deviceId,
    required this.bearerToken,
    required this.scopes,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  static const _httpTimeout = Duration(seconds: 15);

  final FamilyKbStore store;
  final EndpointResolver resolver;
  final String deviceId;
  final String bearerToken;
  final List<String> scopes;
  final http.Client _http;

  void close() => _http.close();

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    if (bearerToken.isNotEmpty) 'Authorization': 'Bearer $bearerToken',
  };

  String _cursorPeerId(Uri baseUri) {
    final sorted = List<String>.from(scopes)..sort();
    return 'hub_nas:${baseUri.origin}:$deviceId:${sorted.join(",")}';
  }

  Future<FamilySyncReport?> syncNow({DateTime? now}) async {
    final baseUri = await resolver.resolve();
    if (baseUri == null) return null;

    final clock = now ?? DateTime.now();
    final peerKey = _cursorPeerId(baseUri);
    final cursor = store.getSyncCursor(peerKey);
    final localKbRev = (cursor?['kb_revision'] as int?) ?? 0;
    final pendingOutbox = store.queuedMcpOutbox();

    // 1. Handshake
    final hsResp = await _http
        .post(
          baseUri.resolve('/family/v1/sync/handshake'),
          headers: _headers,
          body: jsonEncode({
            'device_id': deviceId,
            'local_head_seq': (cursor?['last_pushed_seq'] as int?) ?? 0,
            'kb_revision': localKbRev,
            'lexicon_ts': 0,
            'voicepacks_manifest_hash': '',
            'pending_outbox_count': pendingOutbox.length,
          }),
        )
        .timeout(_httpTimeout);
    if (hsResp.statusCode != 200) {
      throw StateError('handshake failed: HTTP ${hsResp.statusCode}');
    }
    final hsJson = jsonDecode(hsResp.body) as Map<String, Object?>;
    final nasKnownSeq = (hsJson['nas_known_seq'] as num?)?.toInt() ?? 0;
    if (nasKnownSeq > 0) {
      // R5.1: Reconcile any unpushed local seq collisions BEFORE acknowledging <= nasKnownSeq.
      store.reconcileHandshakeSeq(deviceId, nasKnownSeq, ackedAtMs: clock.millisecondsSinceEpoch);
    }

    // 2. Push unacked raw_events + queued mcp_outbox
    final eventsToPush = store.unackedEvents(deviceId, afterSeq: nasKnownSeq);
    var ackedSeq = nasKnownSeq;
    var pushedOutbox = 0;
    if (eventsToPush.isNotEmpty || pendingOutbox.isNotEmpty) {
      if (eventsToPush.isNotEmpty) {
        store.markPushAttempted(deviceId, [for (final ev in eventsToPush) (ev['seq']! as num).toInt()]);
      }
      final pushResp = await _http
          .post(
            baseUri.resolve('/family/v1/sync/push'),
            headers: _headers,
            body: jsonEncode({
              'device_id': deviceId,
              'events': eventsToPush,
              'outbox_jobs': pendingOutbox,
            }),
          )
          .timeout(_httpTimeout);
      if (pushResp.statusCode != 200) {
        throw StateError('push failed: HTTP ${pushResp.statusCode}');
      }
      final pushJson = jsonDecode(pushResp.body) as Map<String, Object?>;
      ackedSeq = (pushJson['acked_seq'] as num?)?.toInt() ?? nasKnownSeq;
      pushedOutbox = (pushJson['outbox_queued'] as num?)?.toInt() ?? pendingOutbox.length;
      if (ackedSeq > 0) {
        store.markAckedUpTo(deviceId, ackedSeq, ackedAtMs: clock.millisecondsSinceEpoch);
      }
    }

    // 3. Pull delta (cards, lexicon, outbox receipts)
    final pullUri = baseUri.resolve('/family/v1/sync/pull').replace(
      queryParameters: {
        'since_rev': '$localKbRev',
        'scopes': scopes.join(','),
      },
    );
    final pullResp = await _http.get(pullUri, headers: _headers).timeout(_httpTimeout);
    if (pullResp.statusCode != 200) {
      throw StateError('pull failed: HTTP ${pullResp.statusCode}');
    }
    final pullJson = jsonDecode(pullResp.body) as Map<String, Object?>;
    final newKbRev = (pullJson['kb_revision'] as num?)?.toInt() ?? localKbRev;

    var pulledCards = 0;
    for (final raw in (pullJson['memory_cards'] as List<Object?>? ?? const [])) {
      if (store.upsertMemoryCard(Map<String, Object?>.from(raw! as Map))) {
        pulledCards++;
      }
    }

    var pulledLexicon = 0;
    for (final raw in (pullJson['lexicon_entries'] as List<Object?>? ?? const [])) {
      final map = Map<String, Object?>.from(raw! as Map);
      final aliases = (jsonDecode((map['wrong_aliases'] as String?) ?? '[]') as List<Object?>).cast<String>();
      store.upsertLexiconEntry(
        term: map['term']! as String,
        pinyinNorm: map['pinyin_norm']! as String,
        scope: (map['scope'] as String?) ?? 'real:family',
        category: (map['category'] as String?) ?? 'custom',
        wrongAliases: aliases,
        logitBoost: (map['logit_boost'] as num?)?.toDouble() ?? 2.0,
        updatedAtMs: (map['updated_at_ms'] as num?)?.toInt(),
      );
      pulledLexicon++;
    }

    for (final raw in (pullJson['face_anchors'] as List<Object?>? ?? const [])) {
      final map = Map<String, Object?>.from(raw! as Map);
      final embRaw = map['embedding_f32'];
      final embBytes = embRaw is String ? base64Decode(embRaw) : (embRaw is List ? embRaw.cast<int>() : <int>[]);
      store.upsertFaceAnchor(
        anchorId: map['anchor_id']! as String,
        personId: map['person_id']! as String,
        displayName: map['display_name']! as String,
        ageStageTag: map['age_stage_tag'] as String?,
        embeddingF32: embBytes,
        createdAtMs: (map['created_at_ms'] as num?)?.toInt() ?? 0,
        active: (map['active'] as num?)?.toInt() ?? 1,
      );
    }

    for (final raw in (pullJson['mcp_tools_catalog'] as List<Object?>? ?? const [])) {
      final map = Map<String, Object?>.from(raw! as Map);
      final embRaw = map['embedding_f32'];
      final embBytes = embRaw is String ? base64Decode(embRaw) : (embRaw is List ? embRaw.cast<int>() : <int>[]);
      store.upsertMcpTool(
        toolName: map['tool_name']! as String,
        serverId: map['server_id']! as String,
        deliveryMode: (map['delivery_mode'] as String?) ?? 'nas_queueable',
        description: (map['description'] as String?) ?? '',
        inputSchemaJson: (map['input_schema_json'] as String?) ?? '{}',
        embeddingF32: embBytes,
        enabled: (map['enabled'] as num?)?.toInt() ?? 1,
      );
    }

    for (final raw in (pullJson['mcp_outbox'] as List<Object?>? ?? const [])) {
      final map = Map<String, Object?>.from(raw! as Map);
      store.updateMcpOutboxState(
        map['job_id']! as String,
        map['state']! as String,
        resultSummary: map['result_summary'] as String?,
        nowMs: (map['updated_at_ms'] as num?)?.toInt(),
      );
    }

    store.upsertSyncCursor(
      peerId: peerKey,
      lastPulledSeq: ackedSeq,
      lastPushedSeq: ackedSeq,
      kbRevision: newKbRev,
      syncedAtMs: clock.millisecondsSinceEpoch,
    );

    // 4. Trim acked L0 raw_events older than 14 days and checkpoint WAL.
    final cutoffMs = clock.subtract(const Duration(days: 14)).millisecondsSinceEpoch;
    final trimmed = store.trimAckedRawEvents(cutoffMs);
    store.checkpointAndVacuum();

    return FamilySyncReport(
      ackedSeq: ackedSeq,
      pushedEvents: eventsToPush.length,
      pushedOutbox: pushedOutbox,
      pulledCards: pulledCards,
      pulledLexicon: pulledLexicon,
      trimmedRawEvents: trimmed,
      kbRevision: newKbRev,
    );
  }
}
