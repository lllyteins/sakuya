import 'dart:convert';

import 'package:crypto/crypto.dart';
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
    this.recoveredEvents = 0,
    this.unverifiedEvents = const [],
    this.hubId,
  });

  final int ackedSeq;
  final int pushedEvents;
  final int pushedOutbox;
  final int pulledCards;
  final int pulledLexicon;
  final int trimmedRawEvents;
  final int kbRevision;
  final int recoveredEvents;
  final List<String> unverifiedEvents;
  final String? hubId;
}

/// Runs the 4-step `/family/v1/sync/*` catch-up cycle on home Wi-Fi or nightly BGProcessingTask.
/// Single-flight per instance, closeable, checks [isCurrent] at every async boundary,
/// and verifies per-event NAS receipts & stable `hub_id` before acknowledging or rebasing.
class FamilySyncClient {
  FamilySyncClient({
    required this.store,
    required this.resolver,
    required this.deviceId,
    required this.bearerToken,
    required this.scopes,
    bool Function()? isCurrent,
    http.Client? httpClient,
  }) : _isCurrent = isCurrent ?? (() => true),
       _http = httpClient ?? http.Client(),
       _ownsClient = httpClient == null;

  static const _httpTimeout = Duration(seconds: 15);
  static const _maxReceiptChecksPerBatch = 128;

  final FamilyKbStore store;
  final EndpointResolver resolver;
  final String deviceId;
  final String bearerToken;
  final List<String> scopes;
  final bool Function() _isCurrent;
  final http.Client _http;
  final bool _ownsClient;

  bool _closed = false;
  Future<FamilySyncReport?>? _inFlight;

  bool get _active => !_closed && _isCurrent();

  void close() {
    _closed = true;
    if (_ownsClient) _http.close();
  }

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    if (bearerToken.isNotEmpty) 'Authorization': 'Bearer $bearerToken',
  };

  List<String> get _authorizedSortedScopes {
    final allowed = FamilyKbStore.authorizedScopesForDevice(deviceId, allowedScopes: scopes).toList()..sort();
    return allowed;
  }

  String _originPeerId(Uri baseUri) => 'origin:${baseUri.origin}';
  String _hubPeerId(String hubId) => 'id:$hubId';

  String _cursorKey(String peerId) => 'hub_nas:$peerId:$deviceId:${_authorizedSortedScopes.join(",")}';

  static String payloadSha256Hex(String payloadJson) => sha256.convert(utf8.encode(payloadJson)).toString();

  Future<FamilySyncReport?> syncNow({DateTime? now}) {
    if (!_active || deviceId.isEmpty || _authorizedSortedScopes.isEmpty) {
      return Future.value(null);
    }
    final existing = _inFlight;
    if (existing != null) return existing;
    final future = _runSync(now: now).whenComplete(() {
      _inFlight = null;
    });
    _inFlight = future;
    return future;
  }

  Future<FamilySyncReport?> _runSync({DateTime? now}) async {
    final baseUri = await resolver.resolve();
    if (baseUri == null || !_active) return null;

    final clock = now ?? DateTime.now();
    final originPeer = _originPeerId(baseUri);
    final originCursor = store.getSyncCursor(_cursorKey(originPeer));
    final pendingOutbox = store.queuedMcpOutbox();
    final uncertain = store.uncertainPushedEvents(deviceId);

    // Derive expected_hub_id if previous uncertain events recorded a stable `id:<hub_id>` peer.
    String? expectedHubId;
    for (final ev in uncertain) {
      final ap = (ev['attempt_peer'] as String?) ?? '';
      if (ap.startsWith('id:') && ap.length > 3) {
        expectedHubId = ap.substring(3);
        break;
      }
    }

    // 1. Handshake (with per-event receipt checks for any previously attempted/uncertain events).
    final firstBatchChecks = uncertain.take(_maxReceiptChecksPerBatch).map(_toReceiptCheck).toList();
    final hsResp = await _http
        .post(
          baseUri.resolve('/family/v1/sync/handshake'),
          headers: _headers,
          body: jsonEncode({
            'device_id': deviceId,
            if (expectedHubId != null) 'expected_hub_id': expectedHubId,
            'local_head_seq': (originCursor?['last_pushed_seq'] as int?) ?? 0,
            'kb_revision': (originCursor?['kb_revision'] as int?) ?? 0,
            'lexicon_ts': 0,
            'voicepacks_manifest_hash': '',
            'pending_outbox_count': pendingOutbox.length,
            if (firstBatchChecks.isNotEmpty) 'receipt_checks': firstBatchChecks,
          }),
        )
        .timeout(_httpTimeout);
    if (!_active) return null;
    if (hsResp.statusCode != 200) {
      throw StateError('handshake failed: HTTP ${hsResp.statusCode}');
    }
    final hsJson = jsonDecode(hsResp.body) as Map<String, Object?>;
    final hubId = (hsJson['hub_id'] as String?)?.trim();
    final hasStableHub = hubId != null && hubId.isNotEmpty;
    if (expectedHubId != null && hasStableHub && hubId != expectedHubId) {
      throw StateError('handshake hub_id mismatch: expected $expectedHubId got $hubId');
    }

    final verifiedPeer = hasStableHub ? _hubPeerId(hubId) : originPeer;
    final peerCursorKey = _cursorKey(verifiedPeer);
    final cursor = store.getSyncCursor(peerCursorKey) ?? originCursor;
    final localKbRev = (cursor?['kb_revision'] as int?) ?? 0;
    final prevAckedSeq = (cursor?['last_pushed_seq'] as int?) ?? 0;

    final nasKnownSeq = (hsJson['nas_known_seq'] as num?)?.toInt() ?? 0;
    if (nasKnownSeq < 0) {
      throw StateError('handshake invalid nas_known_seq: $nasKnownSeq');
    }

    // Reconcile per-event receipts BEFORE reconcileHandshakeSeq.
    var recoveredEvents = 0;
    final unverifiedEvents = <String>[];
    if (uncertain.isNotEmpty) {
      final allReceipts = <String, int>{};
      final firstReceipts = _parseReceipts(hsJson['receipts'], firstBatchChecks);
      allReceipts.addAll(firstReceipts);

      // Additional batches if > 128 uncertain events.
      for (var offset = _maxReceiptChecksPerBatch; offset < uncertain.length; offset += _maxReceiptChecksPerBatch) {
        if (!_active) return null;
        final batch = uncertain.skip(offset).take(_maxReceiptChecksPerBatch).map(_toReceiptCheck).toList();
        final moreResp = await _http
            .post(
              baseUri.resolve('/family/v1/sync/handshake'),
              headers: _headers,
              body: jsonEncode({
                'device_id': deviceId,
                if (hasStableHub) 'expected_hub_id': hubId,
                'local_head_seq': prevAckedSeq,
                'kb_revision': localKbRev,
                'receipt_checks': batch,
              }),
            )
            .timeout(_httpTimeout);
        if (!_active) return null;
        if (moreResp.statusCode != 200) {
          throw StateError('handshake receipt batch failed: HTTP ${moreResp.statusCode}');
        }
        final moreJson = jsonDecode(moreResp.body) as Map<String, Object?>;
        final moreHub = (moreJson['hub_id'] as String?)?.trim();
        if (hasStableHub && moreHub != hubId) {
          throw StateError('handshake hub_id changed mid-session');
        }
        allReceipts.addAll(_parseReceipts(moreJson['receipts'], batch));
      }

      if (allReceipts.isNotEmpty) {
        final rec = store.reconcileEventReceipts(
          deviceId,
          verifiedPeer: verifiedPeer,
          receipts: allReceipts,
          ackedAtMs: clock.millisecondsSinceEpoch,
        );
        recoveredEvents += rec.recovered;
        unverifiedEvents.addAll(rec.unverified);
      } else if (!hasStableHub) {
        // Legacy server did not return receipts for uncertain events: cannot infer from old watermark.
        unverifiedEvents.addAll(uncertain.map((e) => e['event_id']! as String));
      }
    }

    if (!_active) return null;
    if (nasKnownSeq > 0) {
      if (hasStableHub || unverifiedEvents.isEmpty) {
        store.reconcileHandshakeSeq(deviceId, nasKnownSeq, ackedAtMs: clock.millisecondsSinceEpoch);
      }
    }

    // 2. Push unacked raw_events + queued mcp_outbox.
    final eventsToPush = store.unackedEvents(deviceId, afterSeq: nasKnownSeq).where((ev) {
      final eid = ev['event_id'] as String?;
      return eid == null || !unverifiedEvents.contains(eid);
    }).toList();

    var ackedSeq = nasKnownSeq;
    var pushedEvents = 0;
    var pushedOutbox = 0;
    if (eventsToPush.isNotEmpty || pendingOutbox.isNotEmpty) {
      if (eventsToPush.isNotEmpty) {
        // MUST persist markPushAttempted BEFORE HTTP push.
        store.markPushAttempted(
          deviceId,
          [for (final ev in eventsToPush) (ev['seq']! as num).toInt()],
          attemptPeer: verifiedPeer,
        );
      }
      final pushResp = await _http
          .post(
            baseUri.resolve('/family/v1/sync/push'),
            headers: _headers,
            body: jsonEncode({
              'device_id': deviceId,
              if (hasStableHub) 'expected_hub_id': hubId,
              'events': eventsToPush,
              'outbox_jobs': pendingOutbox,
            }),
          )
          .timeout(_httpTimeout);
      if (!_active) return null;
      if (pushResp.statusCode != 200) {
        throw StateError('push failed: HTTP ${pushResp.statusCode}');
      }
      final pushJson = jsonDecode(pushResp.body) as Map<String, Object?>;
      final pushHubId = (pushJson['hub_id'] as String?)?.trim();
      if (hasStableHub && pushHubId != hubId) {
        throw StateError('push hub_id mismatch: expected $hubId got $pushHubId');
      }

      final respAckedSeq = (pushJson['acked_seq'] as num?)?.toInt() ?? nasKnownSeq;
      if (respAckedSeq < nasKnownSeq) {
        throw StateError('push regressed acked_seq: $respAckedSeq < $nasKnownSeq');
      }

      if (eventsToPush.isNotEmpty) {
        final sentIds = {for (final ev in eventsToPush) ev['event_id']! as String};
        final lastSentSeq = (eventsToPush.last['seq']! as num).toInt();
        final rawConfirmed = pushJson['confirmed_event_ids'];
        if (rawConfirmed != null) {
          if (rawConfirmed is! List) {
            throw StateError('push invalid confirmed_event_ids');
          }
          final confirmedSet = rawConfirmed.whereType<String>().toSet();
          if (confirmedSet.length != sentIds.length || !confirmedSet.containsAll(sentIds)) {
            throw StateError('push confirmed_event_ids mismatch with sent events');
          }
          if (respAckedSeq < lastSentSeq) {
            throw StateError('push acked_seq $respAckedSeq below last sent seq $lastSentSeq');
          }
          store.markEventIdsAcked(
            deviceId,
            sentIds,
            ackedAtMs: clock.millisecondsSinceEpoch,
            ackedSeq: respAckedSeq,
          );
        } else {
          // Legacy server fallback: require accepted_count and acked_seq covering the batch.
          final acceptedCount = (pushJson['accepted_count'] as num?)?.toInt() ?? 0;
          if (acceptedCount < eventsToPush.length || respAckedSeq < lastSentSeq) {
            throw StateError('legacy push incomplete confirmation');
          }
          store.markAckedUpTo(deviceId, respAckedSeq, ackedAtMs: clock.millisecondsSinceEpoch);
        }
        pushedEvents = eventsToPush.length;
      }
      ackedSeq = respAckedSeq;
      pushedOutbox = (pushJson['outbox_queued'] as num?)?.toInt() ?? pendingOutbox.length;
    }

    // 3. Pull delta (cards, lexicon, outbox receipts)
    if (!_active) return null;
    final pullQuery = <String, String>{
      'since_rev': '$localKbRev',
      'scopes': _authorizedSortedScopes.join(','),
      if (hasStableHub) 'expected_hub_id': hubId,
    };
    final pullUri = baseUri.resolve('/family/v1/sync/pull').replace(queryParameters: pullQuery);
    final pullResp = await _http.get(pullUri, headers: _headers).timeout(_httpTimeout);
    if (!_active) return null;
    if (pullResp.statusCode != 200) {
      throw StateError('pull failed: HTTP ${pullResp.statusCode}');
    }
    final pullJson = jsonDecode(pullResp.body) as Map<String, Object?>;
    final pullHubId = (pullJson['hub_id'] as String?)?.trim();
    if (hasStableHub && pullHubId != null && pullHubId.isNotEmpty && pullHubId != hubId) {
      throw StateError('pull hub_id mismatch: expected $hubId got $pullHubId');
    }
    final newKbRev = (pullJson['kb_revision'] as num?)?.toInt() ?? localKbRev;

    var pulledCards = 0;
    for (final raw in (pullJson['memory_cards'] as List<Object?>? ?? const [])) {
      final cardMap = Map<String, Object?>.from(raw! as Map);
      final scope = cardMap['scope'] as String?;
      if (scope != null && !_authorizedSortedScopes.contains(scope)) continue;
      if (store.upsertMemoryCard(cardMap)) {
        pulledCards++;
      }
    }

    var pulledLexicon = 0;
    for (final raw in (pullJson['lexicon_entries'] as List<Object?>? ?? const [])) {
      final map = Map<String, Object?>.from(raw! as Map);
      final scope = (map['scope'] as String?) ?? 'real:family';
      if (!_authorizedSortedScopes.contains(scope)) continue;
      final aliases = (jsonDecode((map['wrong_aliases'] as String?) ?? '[]') as List<Object?>).cast<String>();
      store.upsertLexiconEntry(
        term: map['term']! as String,
        pinyinNorm: map['pinyin_norm']! as String,
        scope: scope,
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

    if (!_active) return null;
    store.upsertSyncCursor(
      peerId: peerCursorKey,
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
      pushedEvents: pushedEvents,
      pushedOutbox: pushedOutbox,
      pulledCards: pulledCards,
      pulledLexicon: pulledLexicon,
      trimmedRawEvents: trimmed,
      kbRevision: newKbRev,
      recoveredEvents: recoveredEvents,
      unverifiedEvents: List<String>.unmodifiable(unverifiedEvents),
      hubId: hasStableHub ? hubId : null,
    );
  }

  static Map<String, Object?> _toReceiptCheck(Map<String, Object?> ev) => {
    'event_id': ev['event_id']! as String,
    'scope': ev['scope']! as String,
    'kind': ev['kind']! as String,
    'payload_sha256': payloadSha256Hex((ev['payload_json'] as String?) ?? ''),
  };

  static Map<String, int> _parseReceipts(Object? raw, List<Map<String, Object?>> checks) {
    if (raw == null) return const {};
    if (raw is! Map) {
      throw StateError('handshake invalid receipts field');
    }
    final out = <String, int>{};
    for (final c in checks) {
      final eid = c['event_id']! as String;
      if (!raw.containsKey(eid)) {
        throw StateError('handshake missing receipt for $eid');
      }
      final val = raw[eid];
      if (val is! num || val.toInt() < 0) {
        throw StateError('handshake invalid receipt value for $eid');
      }
      out[eid] = val.toInt();
    }
    return out;
  }
}
