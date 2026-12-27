import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

part 'family_chat_journal.dart';

enum SaveLocalCardOutcome { created, replayed, conflict, rejected }

class SaveLocalCardResult {
  const SaveLocalCardResult({
    required this.outcome,
    this.cardId,
    this.reason,
  });

  final SaveLocalCardOutcome outcome;
  final String? cardId;
  final String? reason;

  bool get ok => outcome == SaveLocalCardOutcome.created || outcome == SaveLocalCardOutcome.replayed;
}

/// Local SQLite Family Knowledge Base matching spec section 5.2 DDL exactly.
/// Supports 3-scope memory cards (`real:family`, `real:husband`, `real:wife`),
/// FTS5 lexical search, <2ms pinyin homophone hints, negative-feedback lexicon learning,
/// 14-day acked L0 trimming, WAL truncate + incremental vacuum, and 24h orphan cleanup.
class FamilyKbStore {
  FamilyKbStore._(this._db);

  final Database _db;

  static FamilyKbStore open(String path) {
    final db = path == ':memory:' ? sqlite3.openInMemory() : sqlite3.open(path);
    db.execute('PRAGMA journal_mode = WAL;');
    db.execute('PRAGMA synchronous = NORMAL;');
    db.execute('PRAGMA auto_vacuum = INCREMENTAL;');
    db.execute('PRAGMA foreign_keys = ON;');
    db.execute(_schemaSql);
    // Idempotent migrations for existing on-disk DBs.
    final cols = db.select('PRAGMA table_info(raw_events)');
    final colNames = cols.map((r) => r['name'] as String).toSet();
    if (!colNames.contains('local_distilled')) {
      db.execute('ALTER TABLE raw_events ADD COLUMN local_distilled INTEGER NOT NULL DEFAULT 0;');
    }
    if (!colNames.contains('pushed_attempt')) {
      db.execute('ALTER TABLE raw_events ADD COLUMN pushed_attempt INTEGER NOT NULL DEFAULT 0;');
    }
    if (!colNames.contains('acked_at_ms')) {
      db.execute('ALTER TABLE raw_events ADD COLUMN acked_at_ms INTEGER NOT NULL DEFAULT 0;');
    }
    if (!colNames.contains('attempt_peer')) {
      db.execute("ALTER TABLE raw_events ADD COLUMN attempt_peer TEXT NOT NULL DEFAULT '';");
    }
    // Idempotent migration for pre-existing `local_chat_turns` tables on upgraded devices.
    final chatCols = db.select('PRAGMA table_info(local_chat_turns)');
    final chatColNames = chatCols.map((r) => r['name'] as String).toSet();
    if (!chatColNames.contains('updated_at_ms')) {
      db.execute('ALTER TABLE local_chat_turns ADD COLUMN updated_at_ms INTEGER NOT NULL DEFAULT 0;');
    }
    if (!chatColNames.contains('cloud_use')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN cloud_use TEXT NOT NULL DEFAULT 'none';");
    }
    if (!chatColNames.contains('tool_state')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN tool_state TEXT NOT NULL DEFAULT 'none';");
    }
    if (!chatColNames.contains('seq')) {
      db.execute('ALTER TABLE local_chat_turns ADD COLUMN seq INTEGER NOT NULL DEFAULT 0;');
    }
    if (!chatColNames.contains('read_scopes')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN read_scopes TEXT NOT NULL DEFAULT '[]';");
    }
    if (!chatColNames.contains('session_id')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN session_id TEXT NOT NULL DEFAULT '';");
    }
    if (!chatColNames.contains('reply')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN reply TEXT NOT NULL DEFAULT '';");
    }
    if (!chatColNames.contains('status')) {
      db.execute("ALTER TABLE local_chat_turns ADD COLUMN status TEXT NOT NULL DEFAULT 'pending';");
    }
    // Idempotent R5b migration: seed persistent per-device seq watermarks from existing raw_events.
    db.execute('''
      INSERT INTO device_seq_watermarks(device_id, last_seq)
      SELECT device_id, MAX(seq) FROM raw_events GROUP BY device_id
      ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq);
    ''');
    return FamilyKbStore._(db);
  }

  void close() => _db.close();

  /// Appends an immutable L0 raw_event with strictly monotonic per-device `seq`.
  /// Uses persistent `device_seq_watermarks` so trimming old acked rows never resets `seq` to 1.
  /// If an event with [eventId] already exists, returns its existing `seq` without
  /// duplicating the row so retries remain idempotent.
  int appendRawEvent({
    required String deviceId,
    required String eventId,
    required String scope,
    required String kind,
    required Map<String, Object?> payload,
    required int createdAtMs,
    bool localDistilled = false,
  }) {
    final existing = _db.select('SELECT seq FROM raw_events WHERE event_id = ?', [eventId]);
    if (existing.isNotEmpty) {
      return existing.first['seq'] as int;
    }
    final rawRes = _db.select(
      'SELECT COALESCE(MAX(seq), 0) AS max_seq FROM raw_events WHERE device_id = ?',
      [deviceId],
    );
    final wmRes = _db.select(
      'SELECT last_seq FROM device_seq_watermarks WHERE device_id = ?',
      [deviceId],
    );
    final rawMax = rawRes.first['max_seq'] as int;
    final wmMax = wmRes.isEmpty ? 0 : (wmRes.first['last_seq'] as int);
    final nextSeq = max(rawMax, wmMax) + 1;
    _db.execute(
      '''INSERT INTO raw_events(device_id, seq, event_id, scope, kind, payload_json, created_at_ms, nas_acked, local_distilled, pushed_attempt, acked_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, 0, 0)''',
      [deviceId, nextSeq, eventId, scope, kind, jsonEncode(payload), createdAtMs, localDistilled ? 1 : 0],
    );
    _db.execute(
      '''INSERT INTO device_seq_watermarks(device_id, last_seq)
         VALUES (?, ?)
         ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
      [deviceId, nextSeq],
    );
    return nextSeq;
  }

  List<Map<String, Object?>> pendingLocalDistillEvents({String? deviceId, String? scope, int limit = 30}) {
    final where = <String>[
      'local_distilled = 0',
      "kind IN ('chat_turn', 'quick_note', 'voice_note')",
    ];
    final args = <Object?>[];
    if (deviceId != null) {
      where.add('device_id = ?');
      args.add(deviceId);
    }
    if (scope != null && scope.isNotEmpty) {
      where.add('scope = ?');
      args.add(scope);
    }
    args.add(limit);
    final rows = _db.select(
      '''SELECT device_id, seq, event_id, scope, kind, payload_json, created_at_ms
         FROM raw_events
         WHERE ${where.join(' AND ')}
         ORDER BY seq ASC LIMIT ?''',
      args,
    );
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  void markLocalDistilledUpTo(String deviceId, int maxSeq) {
    _db.execute(
      'UPDATE raw_events SET local_distilled = 1 WHERE device_id = ? AND seq <= ?',
      [deviceId, maxSeq],
    );
  }

  void markLocalDistilledSeqs(String deviceId, Iterable<int> seqs) {
    final list = seqs.toList();
    if (list.isEmpty) return;
    final placeholders = List.filled(list.length, '?').join(', ');
    _db.execute(
      'UPDATE raw_events SET local_distilled = 1 WHERE device_id = ? AND seq IN ($placeholders)',
      [deviceId, ...list],
    );
  }

  List<Map<String, Object?>> unackedEvents(String deviceId, {int afterSeq = 0}) {
    final rows = _db.select(
      '''SELECT device_id, seq, event_id, scope, kind, payload_json, created_at_ms
         FROM raw_events
         WHERE device_id = ? AND seq > ? AND nas_acked = 0
         ORDER BY seq ASC''',
      [deviceId, afterSeq],
    );
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  /// Marks specific seqs as having been sent over the wire to NAS (`pushed_attempt = 1`).
  /// Used by [reconcileHandshakeSeq] to distinguish truly undelivered local events (which must be
  /// rebased on seq collision after a legacy upgrade) from in-flight events whose HTTP ack was lost.
  void markPushAttempted(String deviceId, Iterable<int> seqs, {String attemptPeer = ''}) {
    final list = seqs.toList();
    if (list.isEmpty) return;
    final placeholders = List.filled(list.length, '?').join(', ');
    _db.execute(
      'UPDATE raw_events SET pushed_attempt = 1, attempt_peer = ? WHERE device_id = ? AND seq IN ($placeholders)',
      [attemptPeer, deviceId, ...list],
    );
  }

  List<Map<String, Object?>> uncertainPushedEvents(String deviceId) {
    final rows = _db.select(
      '''SELECT device_id, seq, event_id, scope, kind, payload_json, created_at_ms, attempt_peer
         FROM raw_events
         WHERE device_id = ? AND nas_acked = 0 AND pushed_attempt = 1
         ORDER BY seq ASC''',
      [deviceId],
    );
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  /// Reconciles per-event receipts from NAS handshake.
  /// Returns `(recovered: count of positive receipts acked, unverified: event IDs with 0 on legacy peer)`.
  ({int recovered, List<String> unverified}) reconcileEventReceipts(
    String deviceId, {
    required String verifiedPeer,
    required Map<String, int> receipts,
    required int ackedAtMs,
  }) {
    if (receipts.isEmpty) return (recovered: 0, unverified: const []);
    final isStableHub = verifiedPeer.startsWith('id:');
    var recovered = 0;
    final unverified = <String>[];
    _db.execute('BEGIN IMMEDIATE');
    try {
      for (final entry in receipts.entries) {
        final eventId = entry.key;
        final receiptSeq = entry.value;
        if (receiptSeq > 0) {
          _db.execute(
            '''UPDATE raw_events
               SET nas_acked = 1,
                   acked_at_ms = CASE WHEN acked_at_ms > 0 THEN acked_at_ms ELSE ? END
               WHERE device_id = ? AND event_id = ? AND nas_acked = 0''',
            [ackedAtMs, deviceId, eventId],
          );
          if (_db.updatedRows > 0) recovered += 1;
          _db.execute(
            '''INSERT INTO device_seq_watermarks(device_id, last_seq)
               VALUES (?, ?)
               ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
            [deviceId, receiptSeq],
          );
        } else if (isStableHub) {
          // Confirmed same hub returned 0: safe to clear pushed_attempt so it can be rebased & resent.
          _db.execute(
            '''UPDATE raw_events
               SET pushed_attempt = 0, attempt_peer = ''
               WHERE device_id = ? AND event_id = ? AND nas_acked = 0''',
            [deviceId, eventId],
          );
        } else {
          // Legacy origin peer returned 0: cannot prove DB identity, keep uncertain.
          unverified.add(eventId);
        }
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return (recovered: recovered, unverified: unverified);
  }

  void markEventIdsAcked(
    String deviceId,
    Iterable<String> eventIds, {
    required int ackedAtMs,
    int? ackedSeq,
  }) {
    final ids = eventIds.toList();
    if (ids.isEmpty) return;
    final placeholders = List.filled(ids.length, '?').join(', ');
    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute(
        '''UPDATE raw_events
           SET nas_acked = 1,
               acked_at_ms = CASE WHEN acked_at_ms > 0 THEN acked_at_ms ELSE ? END
           WHERE device_id = ? AND event_id IN ($placeholders)''',
        [ackedAtMs, deviceId, ...ids],
      );
      if (ackedSeq != null && ackedSeq > 0) {
        _db.execute(
          '''INSERT INTO device_seq_watermarks(device_id, last_seq)
             VALUES (?, ?)
             ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
          [deviceId, ackedSeq],
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// R5.1: Atomically reconciles local unacked events with [nasKnownSeq] returned by handshake.
  /// - Any unacked event with `seq <= nasKnownSeq` and `pushed_attempt = 0` was NEVER sent to NAS
  ///   (e.g. legacy DB trimmed empty before upgrade, so offline write got `seq = 1`). It is
  ///   rebased atomically to `> max(nasKnownSeq, maxExistingSeq)` while preserving exact order
  ///   and `event_id` so it is never silently swallowed by `markAckedUpTo(nasKnownSeq)`.
  /// - Any unacked event with `seq <= nasKnownSeq` and `pushed_attempt = 1` was already sent
  ///   and is confirmed by NAS, so it is safely marked acked without re-sending.
  int reconcileHandshakeSeq(String deviceId, int nasKnownSeq, {int? ackedAtMs}) {
    if (nasKnownSeq <= 0) return 0;
    var rebasedCount = 0;
    _db.execute('BEGIN IMMEDIATE');
    try {
      final colliding = _db.select(
        '''SELECT seq, event_id FROM raw_events
           WHERE device_id = ? AND nas_acked = 0 AND pushed_attempt = 0 AND seq <= ?
           ORDER BY seq ASC''',
        [deviceId, nasKnownSeq],
      );
      if (colliding.isNotEmpty) {
        // Also collect any higher unpushed unacked events so relative ordering stays monotonic.
        final allUnpushed = _db.select(
          '''SELECT seq, event_id FROM raw_events
             WHERE device_id = ? AND nas_acked = 0 AND pushed_attempt = 0
             ORDER BY seq ASC''',
          [deviceId],
        );
        final maxRawRes = _db.select(
          'SELECT COALESCE(MAX(seq), 0) AS m FROM raw_events WHERE device_id = ?',
          [deviceId],
        );
        final wmRes = _db.select(
          'SELECT last_seq FROM device_seq_watermarks WHERE device_id = ?',
          [deviceId],
        );
        var base = max(nasKnownSeq, max(maxRawRes.first['m'] as int, wmRes.isEmpty ? 0 : wmRes.first['last_seq'] as int));

        // Phase 1: move to temporary negative seqs to avoid PRIMARY KEY (device_id, seq) collisions.
        for (var i = 0; i < allUnpushed.length; i++) {
          final evId = allUnpushed[i]['event_id'] as String;
          _db.execute(
            'UPDATE raw_events SET seq = ? WHERE device_id = ? AND event_id = ?',
            [-(i + 1), deviceId, evId],
          );
        }
        // Phase 2: assign strictly monotonic seqs starting at base + 1.
        for (var i = 0; i < allUnpushed.length; i++) {
          base += 1;
          final evId = allUnpushed[i]['event_id'] as String;
          _db.execute(
            'UPDATE raw_events SET seq = ? WHERE device_id = ? AND event_id = ?',
            [base, deviceId, evId],
          );
        }
        rebasedCount = colliding.length;
        _db.execute(
          '''INSERT INTO device_seq_watermarks(device_id, last_seq)
             VALUES (?, ?)
             ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
          [deviceId, base],
        );
      }

      // Now safe to mark seq <= nasKnownSeq as acked (only pushed or already-acked rows remain <= nasKnownSeq).
      final ackTs = ackedAtMs ?? 0;
      _db.execute(
        '''UPDATE raw_events
           SET nas_acked = 1,
               acked_at_ms = CASE WHEN acked_at_ms > 0 THEN acked_at_ms ELSE ? END
           WHERE device_id = ? AND seq <= ?''',
        [ackTs, deviceId, nasKnownSeq],
      );
      _db.execute(
        '''INSERT INTO device_seq_watermarks(device_id, last_seq)
           VALUES (?, ?)
           ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
        [deviceId, nasKnownSeq],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return rebasedCount;
  }

  void markAckedUpTo(String deviceId, int ackedSeq, {int? ackedAtMs}) {
    final ackTs = ackedAtMs ?? 0;
    _db.execute(
      '''UPDATE raw_events
         SET nas_acked = 1,
             acked_at_ms = CASE WHEN acked_at_ms > 0 THEN acked_at_ms ELSE ? END
         WHERE device_id = ? AND seq <= ?''',
      [ackTs, deviceId, ackedSeq],
    );
    if (ackedSeq > 0) {
      _db.execute(
        '''INSERT INTO device_seq_watermarks(device_id, last_seq)
           VALUES (?, ?)
           ON CONFLICT(device_id) DO UPDATE SET last_seq = MAX(device_seq_watermarks.last_seq, excluded.last_seq)''',
        [deviceId, ackedSeq],
      );
    }
  }

  int rawEventCount({String? deviceId}) {
    final rows = deviceId == null
        ? _db.select('SELECT COUNT(*) AS c FROM raw_events')
        : _db.select('SELECT COUNT(*) AS c FROM raw_events WHERE device_id = ?', [deviceId]);
    return rows.first['c'] as int;
  }

  /// Trims acked L0 events older than `cutoffMs` measured by ack time (falling back to creation
  /// time only for legacy rows without `acked_at_ms`), while never trimming events pending local distillation.
  int trimAckedRawEvents(int cutoffMs) {
    _db.execute(
      '''DELETE FROM raw_events
         WHERE nas_acked = 1
           AND (local_distilled = 1 OR kind NOT IN ('chat_turn', 'quick_note', 'voice_note'))
           AND (CASE WHEN acked_at_ms > 0 THEN acked_at_ms ELSE created_at_ms END) < ?''',
      [cutoffMs],
    );
    return _db.updatedRows;
  }

  /// Upserts a memory card using `(updated_at_ms, current_basis_seq)` conflict ordering and FTS5 sync.
  /// Rejects cross-scope overwrites for an existing `card_id` (R3).
  bool upsertMemoryCard(Map<String, Object?> card) {
    final cardId = card['card_id'] as String;
    final incomingScope = card['scope'] as String?;
    final incomingBasis = ((card['current_basis_seq'] as num?) ?? 0).toInt();
    final incomingUpdated = ((card['updated_at_ms'] as num?) ?? DateTime.now().millisecondsSinceEpoch).toInt();
    final status = (card['status'] as String?) ?? 'current';
    final existing = _db.select(
      'SELECT scope, current_basis_seq, updated_at_ms, row_rev FROM memory_cards WHERE card_id = ?',
      [cardId],
    );
    if (existing.isNotEmpty) {
      final curScope = existing.first['scope'] as String?;
      if (curScope != null && incomingScope != null && curScope != incomingScope) {
        return false;
      }
      final curBasis = existing.first['current_basis_seq'] as int;
      final curUpdated = existing.first['updated_at_ms'] as int;
      if (incomingUpdated < curUpdated) return false;
      if (incomingUpdated == curUpdated && curBasis > 0 && incomingBasis > 0 && incomingBasis < curBasis) {
        return false;
      }
      final nextRev = (existing.first['row_rev'] as int) + 1;
      _db.execute(
        '''UPDATE memory_cards
           SET scope = ?, kind = ?, status = ?, row_rev = ?, current_basis_seq = ?,
               title = ?, body_text = ?, keywords_json = ?, evidence_json = ?,
               pinned = ?, expires_at_ms = ?, updated_at_ms = ?
           WHERE card_id = ?''',
        [
          card['scope'],
          card['kind'],
          status,
          nextRev,
          incomingBasis,
          card['title'],
          card['body_text'],
          card['keywords_json'] ?? '[]',
          card['evidence_json'] ?? '[]',
          card['pinned'] ?? 0,
          card['expires_at_ms'],
          incomingUpdated,
          cardId,
        ],
      );
    } else {
      _db.execute(
        '''INSERT INTO memory_cards(
             card_id, scope, kind, status, row_rev, current_basis_seq,
             title, body_text, keywords_json, evidence_json, pinned, expires_at_ms, updated_at_ms)
           VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          cardId,
          card['scope'],
          card['kind'],
          status,
          incomingBasis,
          card['title'],
          card['body_text'],
          card['keywords_json'] ?? '[]',
          card['evidence_json'] ?? '[]',
          card['pinned'] ?? 0,
          card['expires_at_ms'],
          incomingUpdated,
        ],
      );
    }
    _db.execute('DELETE FROM memory_cards_fts WHERE card_id = ?', [cardId]);
    if (status == 'current') {
      _db.execute(
        '''INSERT INTO memory_cards_fts(card_id, scope, title, body_text, keywords_json)
           VALUES (?, ?, ?, ?, ?)''',
        [cardId, card['scope'], card['title'], card['body_text'], card['keywords_json'] ?? '[]'],
      );
    }
    return true;
  }

  static final Random _rand = Random();

  static String _randHex(int len) =>
      List.generate(len, (_) => _rand.nextInt(16).toRadixString(16)).join();

  /// Extracts normalized tokens from Chinese/Latin/numeric phrases so FTS5 has
  /// useful index terms even when callers omit explicit `keywords`.
  static List<String> extractNormalizedKeywords(String title, String bodyText) {
    final combined = '$title $bodyText';
    final parts = combined
        .split(RegExp(r'[\s,，。！？；：、（）()【】\[\]「」""''·/\\\-_]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    return parts.take(16).toList();
  }

  static String _payloadHash({
    required String scope,
    required String kind,
    required String title,
    required String bodyText,
  }) => sha256.convert(utf8.encode('$scope\u0000$kind\u0000$title\u0000$bodyText')).toString();

  /// Standalone write-through with explicit [SaveLocalCardOutcome] (R5.2 / R5.3):
  /// - Uses persistent `operation_ledger` (storing only payload SHA-256 hash, no raw private text)
  ///   independent of trimmed `raw_events`, so replaying an already-executed operation after
  ///   archive + trim NEVER resurrects the archived card or bumps `row_rev`.
  /// - Same operation key with a DIFFERENT payload returns [SaveLocalCardOutcome.conflict]
  ///   with zero writes to `memory_cards`, FTS5, or `raw_events`.
  SaveLocalCardResult saveLocalMemoryCardChecked({
    required String deviceId,
    String? cardId,
    String? sourceId,
    required String scope,
    Iterable<String>? allowedScopes,
    required String kind,
    required String title,
    required String bodyText,
    List<String> keywords = const [],
    List<Map<String, Object?>> evidence = const [],
    bool pinned = false,
    int? expiresAtMs,
    int? nowMs,
  }) {
    final authorized = authorizedScopesForDevice(deviceId, allowedScopes: allowedScopes);
    if (!authorized.contains(scope)) {
      return const SaveLocalCardResult(outcome: SaveLocalCardOutcome.rejected, reason: 'scope_not_authorized');
    }
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final cleanSource = sourceId?.trim();
    final hasOpKey = cleanSource != null && cleanSource.isNotEmpty;
    final opKey = hasOpKey ? 'op_${deviceId}_$cleanSource' : null;
    final id = (cardId != null && cardId.isNotEmpty)
        ? cardId
        : hasOpKey
            ? 'src_${deviceId}_$cleanSource'
            : 'local_${deviceId}_${ts}_${_randHex(6)}';
    final effectiveKeywords = keywords.isNotEmpty
        ? keywords
        : extractNormalizedKeywords(title, bodyText);
    final eventId = hasOpKey
        ? 'cardup_${deviceId}_$cleanSource'
        : 'cardup_${id}_${ts}_${_randHex(4)}';
    final hash = _payloadHash(scope: scope, kind: kind, title: title, bodyText: bodyText);
    final cardMap = <String, Object?>{
      'card_id': id,
      'scope': scope,
      'kind': kind,
      'status': 'current',
      'current_basis_seq': 0,
      'title': title,
      'body_text': bodyText,
      'keywords_json': jsonEncode(effectiveKeywords),
      'evidence_json': jsonEncode(evidence),
      'pinned': pinned ? 1 : 0,
      'expires_at_ms': expiresAtMs,
      'updated_at_ms': ts,
    };
    _db.execute('BEGIN IMMEDIATE');
    try {
      if (opKey != null) {
        final ledger = _db.select(
          'SELECT card_id, payload_hash, outcome FROM operation_ledger WHERE op_key = ?',
          [opKey],
        );
        if (ledger.isNotEmpty) {
          final existingCardId = ledger.first['card_id'] as String;
          final existingHash = ledger.first['payload_hash'] as String;
          _db.execute('COMMIT');
          if (existingHash == hash) {
            return SaveLocalCardResult(outcome: SaveLocalCardOutcome.replayed, cardId: existingCardId);
          }
          return SaveLocalCardResult(
            outcome: SaveLocalCardOutcome.conflict,
            cardId: existingCardId,
            reason: 'operation_payload_conflict',
          );
        }
      }
      final dup = _db.select('SELECT scope, kind, payload_json FROM raw_events WHERE event_id = ?', [eventId]);
      if (dup.isNotEmpty) {
        final storedPayloadJson = dup.first['payload_json'] as String? ?? '';
        var samePayload = false;
        try {
          final decoded = jsonDecode(storedPayloadJson);
          if (decoded is Map) {
            final storedHash = _payloadHash(
              scope: (decoded['scope'] as String?) ?? (dup.first['scope'] as String? ?? ''),
              kind: (decoded['kind'] as String?) ?? '',
              title: (decoded['title'] as String?) ?? '',
              bodyText: (decoded['body_text'] as String?) ?? '',
            );
            samePayload = storedHash == hash;
          }
        } catch (_) {}
        _db.execute('COMMIT');
        if (samePayload) {
          return SaveLocalCardResult(outcome: SaveLocalCardOutcome.replayed, cardId: id);
        }
        return SaveLocalCardResult(
          outcome: SaveLocalCardOutcome.conflict,
          cardId: id,
          reason: 'operation_payload_conflict',
        );
      }
      final applied = upsertMemoryCard(cardMap);
      if (!applied) {
        _db.execute('COMMIT');
        return const SaveLocalCardResult(outcome: SaveLocalCardOutcome.rejected, reason: 'upsert_rejected');
      }
      appendRawEvent(
        deviceId: deviceId,
        eventId: eventId,
        scope: scope,
        kind: 'card_upsert',
        payload: cardMap,
        createdAtMs: ts,
        localDistilled: true,
      );
      if (opKey != null) {
        _db.execute(
          '''INSERT INTO operation_ledger(op_key, device_id, scope, card_id, payload_hash, outcome, created_at_ms)
             VALUES (?, ?, ?, ?, ?, 'applied', ?)''',
          [opKey, deviceId, scope, id, hash, ts],
        );
      }
      _db.execute('COMMIT');
      return SaveLocalCardResult(outcome: SaveLocalCardOutcome.created, cardId: id);
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Backward-compatible wrapper returning the saved `card_id` (or throwing on rejected/conflict).
  String saveLocalMemoryCard({
    required String deviceId,
    String? cardId,
    String? sourceId,
    required String scope,
    Iterable<String>? allowedScopes,
    required String kind,
    required String title,
    required String bodyText,
    List<String> keywords = const [],
    List<Map<String, Object?>> evidence = const [],
    bool pinned = false,
    int? expiresAtMs,
    int? nowMs,
  }) {
    final res = saveLocalMemoryCardChecked(
      deviceId: deviceId,
      cardId: cardId,
      sourceId: sourceId,
      scope: scope,
      allowedScopes: allowedScopes,
      kind: kind,
      title: title,
      bodyText: bodyText,
      keywords: keywords,
      evidence: evidence,
      pinned: pinned,
      expiresAtMs: expiresAtMs,
      nowMs: nowMs,
    );
    if (!res.ok || res.cardId == null) {
      throw StateError('saveLocalMemoryCard failed: ${res.outcome.name} (${res.reason ?? ''})');
    }
    return res.cardId!;
  }

  /// Standalone write-through for `voice_note` with unified operation_ledger dedup/conflict
  /// checking. Persists pending `raw_events` (`local_distilled = 0`) and `operation_ledger`
  /// in one transaction without pretending the note is already distilled.
  SaveLocalCardResult saveLocalVoiceNoteChecked({
    required String deviceId,
    required String sourceId,
    required String scope,
    Iterable<String>? allowedScopes,
    required String text,
    String source = 'companion',
    int? nowMs,
  }) {
    final authorized = authorizedScopesForDevice(deviceId, allowedScopes: allowedScopes);
    if (!authorized.contains(scope)) {
      return const SaveLocalCardResult(outcome: SaveLocalCardOutcome.rejected, reason: 'scope_not_authorized');
    }
    final cleanSource = sourceId.trim();
    if (cleanSource.isEmpty) {
      return const SaveLocalCardResult(outcome: SaveLocalCardOutcome.rejected, reason: 'empty_source_id');
    }
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final opKey = 'op_${deviceId}_$cleanSource';
    final eventId = 'voice_${deviceId}_$cleanSource';
    final hash = _payloadHash(scope: scope, kind: 'voice_note', title: '', bodyText: text);
    _db.execute('BEGIN IMMEDIATE');
    try {
      final ledger = _db.select(
        'SELECT card_id, payload_hash FROM operation_ledger WHERE op_key = ?',
        [opKey],
      );
      if (ledger.isNotEmpty) {
        final existingId = ledger.first['card_id'] as String;
        final existingHash = ledger.first['payload_hash'] as String;
        _db.execute('COMMIT');
        if (existingHash == hash) {
          return SaveLocalCardResult(outcome: SaveLocalCardOutcome.replayed, cardId: existingId);
        }
        return SaveLocalCardResult(
          outcome: SaveLocalCardOutcome.conflict,
          cardId: existingId,
          reason: 'operation_payload_conflict',
        );
      }
      final dup = _db.select('SELECT scope, kind, payload_json FROM raw_events WHERE event_id = ?', [eventId]);
      if (dup.isNotEmpty) {
        final storedPayloadJson = dup.first['payload_json'] as String? ?? '';
        var samePayload = false;
        try {
          final decoded = jsonDecode(storedPayloadJson);
          if (decoded is Map) {
            final storedHash = _payloadHash(
              scope: dup.first['scope'] as String? ?? '',
              kind: dup.first['kind'] as String? ?? '',
              title: '',
              bodyText: (decoded['text'] as String?) ?? '',
            );
            samePayload = storedHash == hash;
          }
        } catch (_) {}
        _db.execute('COMMIT');
        if (samePayload) {
          return SaveLocalCardResult(outcome: SaveLocalCardOutcome.replayed, cardId: eventId);
        }
        return SaveLocalCardResult(
          outcome: SaveLocalCardOutcome.conflict,
          cardId: eventId,
          reason: 'operation_payload_conflict',
        );
      }
      appendRawEvent(
        deviceId: deviceId,
        eventId: eventId,
        scope: scope,
        kind: 'voice_note',
        payload: {'text': text, 'source': source},
        createdAtMs: ts,
        localDistilled: false,
      );
      _db.execute(
        '''INSERT INTO operation_ledger(op_key, device_id, scope, card_id, payload_hash, outcome, created_at_ms)
           VALUES (?, ?, ?, ?, ?, 'applied', ?)''',
        [opKey, deviceId, scope, eventId, hash, ts],
      );
      _db.execute('COMMIT');
      return SaveLocalCardResult(outcome: SaveLocalCardOutcome.created, cardId: eventId);
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Atomically commits local distillation results in one transaction, re-verifying
  /// identity, scope authorization, and still-pending `(device_id, event_id, scope)` rows
  /// (never marking completion by old `seq` which may have been rebased).
  int commitLocalDistillation({
    required String deviceId,
    required String scope,
    required Iterable<String> allowedScopes,
    required List<String> pendingEventIds,
    required List<Map<String, Object?>> cards,
    required List<Map<String, Object?>> lexicon,
    required bool Function() isCurrent,
    int? nowMs,
  }) {
    if (pendingEventIds.isEmpty) return 0;
    final authorized = authorizedScopesForDevice(deviceId, allowedScopes: allowedScopes);
    if (!authorized.contains(scope)) return 0;
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var savedCards = 0;

    _db.execute('BEGIN IMMEDIATE');
    try {
      if (!isCurrent()) {
        _db.execute('ROLLBACK');
        return 0;
      }
      final placeholders = List.filled(pendingEventIds.length, '?').join(', ');
      final rows = _db.select(
        '''SELECT event_id, payload_json FROM raw_events
           WHERE device_id = ? AND scope = ? AND local_distilled = 0 AND event_id IN ($placeholders)''',
        [deviceId, scope, ...pendingEventIds],
      );
      if (rows.isEmpty) {
        _db.execute('COMMIT');
        return 0;
      }
      final stillPending = <String, String>{
        for (final r in rows) r['event_id']! as String: (r['payload_json'] as String?) ?? '',
      };

      bool evidenceValid(List<Map<String, Object?>> evList) {
        if (evList.isEmpty) return false;
        for (final ev in evList) {
          final eventId = (ev['event_id'] as String?)?.trim() ?? '';
          final quote = (ev['quote'] as String?)?.trim() ?? '';
          if (eventId.isEmpty || quote.isEmpty) return false;
          final payloadJson = stillPending[eventId];
          if (payloadJson == null) return false;
          if (!_payloadContainsVerbatimQuote(payloadJson, quote)) return false;
        }
        return true;
      }

      final coveredEvents = <String>{};
      final validCards = <Map<String, Object?>>[];
      for (final raw in cards) {
        final cScope = (raw['scope'] as String?)?.trim() ?? '';
        final title = (raw['title'] as String?)?.trim() ?? '';
        final bodyText = (raw['body_text'] as String?)?.trim() ?? '';
        if (cScope != scope || title.isEmpty || bodyText.isEmpty) continue;
        final evRaw = (raw['evidence'] as List<Object?>? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, Object?>.from(e))
            .toList();
        if (!evidenceValid(evRaw)) continue;
        for (final ev in evRaw) {
          coveredEvents.add((ev['event_id']! as String).trim());
        }
        validCards.add({...raw, 'evidence': evRaw});
      }

      final validLex = <Map<String, Object?>>[];
      for (final raw in lexicon) {
        final lScope = (raw['scope'] as String?)?.trim() ?? '';
        final term = (raw['term'] as String?)?.trim() ?? '';
        final pinyin = (raw['pinyin_norm'] as String?)?.trim() ?? '';
        if (lScope != scope || term.isEmpty || pinyin.isEmpty) continue;
        final evRaw = (raw['evidence'] as List<Object?>? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, Object?>.from(e))
            .toList();
        if (!evidenceValid(evRaw)) continue;
        for (final ev in evRaw) {
          coveredEvents.add((ev['event_id']! as String).trim());
        }
        validLex.add(raw);
      }

      // If no valid evidence or not all still-pending events in this batch were covered,
      // do NOT mark uncovered events as complete. If nothing valid at all, rollback.
      if (validCards.isEmpty && validLex.isEmpty) {
        _db.execute('ROLLBACK');
        return 0;
      }

      for (final raw in validCards) {
        final title = (raw['title']! as String).trim();
        final bodyText = (raw['body_text']! as String).trim();
        final kind = (raw['kind'] as String?)?.trim();
        final keywords = (raw['keywords'] as List<Object?>? ?? const [])
            .whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
        final effectiveKeywords = keywords.isNotEmpty ? keywords : extractNormalizedKeywords(title, bodyText);
        final cardId = (raw['card_id'] as String?)?.trim().isNotEmpty == true
            ? (raw['card_id']! as String).trim()
            : 'local_${deviceId}_${ts}_${_randHex(6)}';
        final cardMap = <String, Object?>{
          'card_id': cardId,
          'scope': scope,
          'kind': (kind != null && kind.isNotEmpty) ? kind : 'fact',
          'status': 'current',
          'current_basis_seq': 0,
          'title': title,
          'body_text': bodyText,
          'keywords_json': jsonEncode(effectiveKeywords),
          'evidence_json': jsonEncode(raw['evidence']),
          'pinned': (raw['pinned'] == true || raw['pinned'] == 1) ? 1 : 0,
          'expires_at_ms': (raw['expires_at_ms'] as num?)?.toInt(),
          'updated_at_ms': ts,
        };
        if (upsertMemoryCard(cardMap)) {
          appendRawEvent(
            deviceId: deviceId,
            eventId: 'cardup_${cardId}_${ts}_${_randHex(4)}',
            scope: scope,
            kind: 'card_upsert',
            payload: cardMap,
            createdAtMs: ts,
            localDistilled: true,
          );
          savedCards += 1;
        }
      }

      for (final raw in validLex) {
        final term = (raw['term']! as String).trim();
        final pinyin = (raw['pinyin_norm']! as String).trim();
        final category = (raw['category'] as String?)?.trim().isNotEmpty == true
            ? (raw['category']! as String).trim()
            : 'custom';
        final wrongAliases = (raw['wrong_aliases'] as List<Object?>? ?? const []).whereType<String>().toList();
        upsertLexiconEntry(
          term: term,
          pinyinNorm: pinyin,
          scope: scope,
          category: category,
          wrongAliases: wrongAliases,
          updatedAtMs: ts,
        );
        appendRawEvent(
          deviceId: deviceId,
          eventId: 'lexup_${ts}_${_randHex(6)}',
          scope: scope,
          kind: 'lexicon_upsert',
          payload: {
            'term': term,
            'scope': scope,
            'category': category,
            'pinyin_norm': pinyin,
            'wrong_aliases': wrongAliases,
            'logit_boost': 2.0,
            'updated_at_ms': ts,
          },
          createdAtMs: ts,
          localDistilled: true,
        );
      }

      if (coveredEvents.isNotEmpty) {
        final coveredList = coveredEvents.toList();
        final cPlaceholders = List.filled(coveredList.length, '?').join(', ');
        _db.execute(
          '''UPDATE raw_events
             SET local_distilled = 1
             WHERE device_id = ? AND scope = ? AND local_distilled = 0 AND event_id IN ($cPlaceholders)''',
          [deviceId, scope, ...coveredList],
        );
      }

      _db.execute('COMMIT');
      return savedCards;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  static bool _payloadContainsVerbatimQuote(String payloadJson, String quote) {
    if (payloadJson.contains(quote)) return true;
    try {
      final decoded = jsonDecode(payloadJson);
      return _jsonContainsVerbatim(decoded, quote);
    } catch (_) {
      return false;
    }
  }

  static bool _jsonContainsVerbatim(Object? value, String quote) {
    if (value is String) return value.contains(quote);
    if (value is Map) return value.values.any((v) => _jsonContainsVerbatim(v, quote));
    if (value is List) return value.any((v) => _jsonContainsVerbatim(v, quote));
    return false;
  }

  /// Canonical scope authorization for a device actor (R3.3).
  static Set<String> canonicalScopesForDevice(String deviceId) => switch (deviceId) {
    'dev_husband' => const {'real:family', 'real:husband'},
    'dev_wife' => const {'real:family', 'real:wife'},
    '' => const <String>{},
    _ => {'real:family', 'real:$deviceId'},
  };

  /// Intersects caller-provided [allowedScopes] with the device's canonical scopes.
  static Set<String> authorizedScopesForDevice(String deviceId, {Iterable<String>? allowedScopes}) {
    final base = canonicalScopesForDevice(deviceId);
    if (allowedScopes == null) return base;
    return base.intersection(allowedScopes.toSet());
  }

  /// Archives a local card, removes it from FTS5, and appends a `card_delete` L0 event
  /// ONLY when:
  /// 1. The persisted row's real `scope` is authorized for [deviceId] (R3.3),
  /// 2. The persisted row matches `(cardId, scope, status='current')`, and
  /// 3. The row was actually updated.
  bool archiveLocalMemoryCard({
    required String deviceId,
    required String cardId,
    required String scope,
    Iterable<String>? allowedScopes,
    int? nowMs,
  }) {
    final authorized = authorizedScopesForDevice(deviceId, allowedScopes: allowedScopes);
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var archived = false;
    _db.execute('BEGIN IMMEDIATE');
    try {
      final existing = _db.select(
        'SELECT scope, status FROM memory_cards WHERE card_id = ?',
        [cardId],
      );
      if (existing.isEmpty) {
        _db.execute('COMMIT');
        return false;
      }
      final storedScope = existing.first['scope'] as String? ?? '';
      final storedStatus = existing.first['status'] as String? ?? '';
      if (storedStatus != 'current' || storedScope != scope || !authorized.contains(storedScope)) {
        _db.execute('COMMIT');
        return false;
      }
      _db.execute(
        '''UPDATE memory_cards
           SET status = 'archived', row_rev = row_rev + 1, updated_at_ms = ?
           WHERE card_id = ? AND scope = ? AND status = 'current' ''',
        [ts, cardId, storedScope],
      );
      if (_db.updatedRows > 0) {
        archived = true;
        _db.execute('DELETE FROM memory_cards_fts WHERE card_id = ?', [cardId]);
        _db.execute("UPDATE operation_ledger SET outcome = 'archived' WHERE card_id = ?", [cardId]);
        appendRawEvent(
          deviceId: deviceId,
          eventId: 'carddel_${cardId}_${ts}_${_randHex(4)}',
          scope: storedScope,
          kind: 'card_delete',
          payload: {'card_id': cardId, 'updated_at_ms': ts},
          createdAtMs: ts,
          localDistilled: true,
        );
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return archived;
  }

  /// Standalone write-through for ASR lexicon hotwords: upserts locally + appends `lexicon_upsert`.
  void saveLocalLexiconEntry({
    required String deviceId,
    required String term,
    required String pinyinNorm,
    String scope = 'real:family',
    String category = 'custom',
    List<String> wrongAliases = const [],
    double logitBoost = 2.0,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute('BEGIN IMMEDIATE');
    try {
      upsertLexiconEntry(
        term: term,
        pinyinNorm: pinyinNorm,
        scope: scope,
        category: category,
        wrongAliases: wrongAliases,
        logitBoost: logitBoost,
        updatedAtMs: ts,
      );
      appendRawEvent(
        deviceId: deviceId,
        eventId: 'lexup_${ts}_${_randHex(6)}',
        scope: scope,
        kind: 'lexicon_upsert',
        payload: {
          'term': term,
          'scope': scope,
          'category': category,
          'pinyin_norm': pinyinNorm,
          'wrong_aliases': wrongAliases,
          'logit_boost': logitBoost,
          'updated_at_ms': ts,
        },
        createdAtMs: ts,
        localDistilled: true,
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  int countMemoryCards({String? deviceId, List<String>? scopes}) {
    final effectiveScopes = deviceId != null
        ? authorizedScopesForDevice(deviceId, allowedScopes: scopes).toList()
        : scopes;
    if (effectiveScopes != null && effectiveScopes.isEmpty) return 0;
    final scopeClause = effectiveScopes == null
        ? ''
        : ' AND scope IN (${List.filled(effectiveScopes.length, '?').join(', ')})';
    final rows = _db.select(
      "SELECT COUNT(*) AS c FROM memory_cards WHERE status = 'current'$scopeClause",
      [...?effectiveScopes],
    );
    return rows.first['c'] as int;
  }

  List<Map<String, Object?>> listMemoryCards({String? deviceId, List<String>? scopes, int limit = 100}) {
    final effectiveScopes = deviceId != null
        ? authorizedScopesForDevice(deviceId, allowedScopes: scopes).toList()
        : scopes;
    if (effectiveScopes != null && effectiveScopes.isEmpty) return const [];
    final scopeClause = effectiveScopes == null
        ? ''
        : ' AND scope IN (${List.filled(effectiveScopes.length, '?').join(', ')})';
    final rows = _db.select(
      '''SELECT * FROM memory_cards
         WHERE status = 'current'$scopeClause
         ORDER BY pinned DESC, updated_at_ms DESC
         LIMIT ?''',
      [...?effectiveScopes, limit],
    );
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  List<Map<String, Object?>> listLexiconEntries({String? deviceId, List<String>? scopes}) {
    final effectiveScopes = deviceId != null
        ? authorizedScopesForDevice(deviceId, allowedScopes: scopes).toList()
        : scopes;
    if (effectiveScopes != null && effectiveScopes.isEmpty) return const [];
    final scopeClause = effectiveScopes == null
        ? ''
        : ' WHERE scope IN (${List.filled(effectiveScopes.length, '?').join(', ')})';
    final rows = _db.select(
      'SELECT * FROM lexicon_entries$scopeClause ORDER BY hit_count DESC, updated_at_ms DESC',
      [...?effectiveScopes],
    );
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  static String _escapeLike(String input) =>
      input.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_');

  List<Map<String, Object?>> searchCardsFts(
    String query, {
    String? deviceId,
    List<String>? scopes,
    int limit = 6,
    int? nowMs,
  }) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    final effectiveScopes = deviceId != null
        ? authorizedScopesForDevice(deviceId, allowedScopes: scopes).toList()
        : scopes;
    if (effectiveScopes != null && effectiveScopes.isEmpty) return const [];
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final scopeClause = effectiveScopes == null
        ? ''
        : ' AND c.scope IN (${List.filled(effectiveScopes.length, '?').join(', ')})';

    final out = <Map<String, Object?>>[];
    final seen = <String>{};

    // 1. Fast FTS5 MATCH path (filtered by status, expiry, and visible scopes before LIMIT).
    try {
      final safeQuery = '"${trimmed.replaceAll('"', '""')}"';
      final ftsRows = _db.select(
        '''SELECT c.*
           FROM memory_cards_fts f
           JOIN memory_cards c ON c.card_id = f.card_id
           WHERE memory_cards_fts MATCH ?
             AND c.status = 'current'
             AND (c.expires_at_ms IS NULL OR c.expires_at_ms > ?)$scopeClause
           ORDER BY c.pinned DESC, c.updated_at_ms DESC
           LIMIT ?''',
        [safeQuery, ts, ...?effectiveScopes, limit],
      );
      for (final r in ftsRows) {
        final m = Map<String, Object?>.from(r);
        final id = m['card_id'] as String?;
        if (id != null && seen.add(id)) out.add(m);
      }
    } catch (_) {
      // Malformed FTS syntax falls through to the bounded LIKE substring search below.
    }

    if (out.length >= limit) return out;

    // 2. Bounded substring fallback for CJK short words (e.g. "雨伞" inside "蓝色雨伞在玄关第二格",
    // "伊可新" inside "宝宝今天吃了伊可新") that SQLite unicode61 does not segment.
    // Scans at most 400 recent/pinned visible current unexpired cards.
    final likePattern = '%${_escapeLike(trimmed)}%';
    final fallbackRows = _db.select(
      '''SELECT * FROM (
           SELECT c.*
           FROM memory_cards c
           WHERE c.status = 'current'
             AND (c.expires_at_ms IS NULL OR c.expires_at_ms > ?)$scopeClause
           ORDER BY c.pinned DESC, c.updated_at_ms DESC
           LIMIT 400
         ) sub
         WHERE sub.title LIKE ? ESCAPE '\\'
            OR sub.body_text LIKE ? ESCAPE '\\'
            OR sub.keywords_json LIKE ? ESCAPE '\\'
         ORDER BY sub.pinned DESC, sub.updated_at_ms DESC
         LIMIT ?''',
      [ts, ...?effectiveScopes, likePattern, likePattern, likePattern, limit],
    );
    for (final r in fallbackRows) {
      if (out.length >= limit) break;
      final m = Map<String, Object?>.from(r);
      final id = m['card_id'] as String?;
      if (id != null && seen.add(id)) out.add(m);
    }
    return out;
  }

  void upsertLexiconEntry({
    required String term,
    required String pinyinNorm,
    String scope = 'real:family',
    String category = 'custom',
    List<String> wrongAliases = const [],
    double logitBoost = 2.0,
    int? updatedAtMs,
  }) {
    final ts = updatedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      '''INSERT INTO lexicon_entries(term, scope, category, pinyin_norm, wrong_aliases, logit_boost, hit_count, updated_at_ms)
         VALUES (?, ?, ?, ?, ?, ?, 1, ?)
         ON CONFLICT(term) DO UPDATE SET
           wrong_aliases = excluded.wrong_aliases,
           logit_boost = excluded.logit_boost,
           hit_count = lexicon_entries.hit_count + 1,
           updated_at_ms = excluded.updated_at_ms''',
      [term, scope, category, pinyinNorm, jsonEncode(wrongAliases), logitBoost, ts],
    );
  }

  /// Layer 3 ASR feedback: captures user manual edit `{wrongTerm -> correctTerm}`, boosts
  /// local lexicon weight, and appends a `lexicon_fix` raw_event when [deviceId] is set so
  /// NAS merges and distributes the correction to both spouses' phones.
  void recordLexiconCorrection({
    required String wrongTerm,
    required String correctTerm,
    required String correctPinyinNorm,
    String scope = 'real:family',
    String? deviceId,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final existing = _db.select('SELECT wrong_aliases, logit_boost FROM lexicon_entries WHERE term = ?', [correctTerm]);
    final aliases = <String>{};
    var boost = 2.2;
    if (existing.isNotEmpty) {
      final decoded = (jsonDecode(existing.first['wrong_aliases'] as String) as List<Object?>).cast<String>();
      aliases.addAll(decoded);
      boost = min(3.5, (existing.first['logit_boost'] as num).toDouble() + 0.25);
    }
    if (wrongTerm.trim().isNotEmpty && wrongTerm != correctTerm) {
      aliases.add(wrongTerm.trim());
    }
    upsertLexiconEntry(
      term: correctTerm,
      pinyinNorm: correctPinyinNorm,
      scope: scope,
      wrongAliases: aliases.toList(),
      logitBoost: boost,
      updatedAtMs: ts,
    );
    if (deviceId != null && deviceId.isNotEmpty) {
      appendRawEvent(
        deviceId: deviceId,
        eventId: 'lexfix_${deviceId}_${ts}_$correctPinyinNorm',
        scope: scope,
        kind: 'lexicon_fix',
        payload: {
          'wrong_term': wrongTerm.trim(),
          'correct_term': correctTerm,
          'pinyin_norm': correctPinyinNorm,
        },
        createdAtMs: ts,
      );
    }
  }

  void upsertFaceAnchor({
    required String anchorId,
    required String personId,
    required String displayName,
    String? ageStageTag,
    required List<int> embeddingF32,
    required int createdAtMs,
    required int active,
  }) {
    _db.execute(
      '''INSERT INTO face_anchors(anchor_id, person_id, display_name, age_stage_tag, embedding_f32, created_at_ms, active)
         VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(anchor_id) DO UPDATE SET
           display_name = excluded.display_name,
           age_stage_tag = excluded.age_stage_tag,
           embedding_f32 = excluded.embedding_f32,
           active = excluded.active''',
      [anchorId, personId, displayName, ageStageTag, embeddingF32, createdAtMs, active],
    );
  }

  /// Standalone write-through for family face anchors (`real:family` scope):
  /// writes locally to `face_anchors` and appends `face_anchor_upsert` for late-binding NAS sync.
  void saveLocalFaceAnchor({
    required String deviceId,
    required String anchorId,
    required String personId,
    required String displayName,
    String? ageStageTag,
    required List<int> embeddingF32Bytes,
    bool active = true,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute('BEGIN IMMEDIATE');
    try {
      upsertFaceAnchor(
        anchorId: anchorId,
        personId: personId,
        displayName: displayName,
        ageStageTag: ageStageTag,
        embeddingF32: embeddingF32Bytes,
        createdAtMs: ts,
        active: active ? 1 : 0,
      );
      appendRawEvent(
        deviceId: deviceId,
        eventId: 'faceup_${anchorId}_${ts}_${_randHex(4)}',
        scope: 'real:family',
        kind: 'face_anchor_upsert',
        payload: {
          'anchor_id': anchorId,
          'person_id': personId,
          'display_name': displayName,
          if (ageStageTag != null) 'age_stage_tag': ageStageTag,
          'embedding_f32_b64': base64Encode(embeddingF32Bytes),
          'created_at_ms': ts,
          'active': active ? 1 : 0,
        },
        createdAtMs: ts,
        localDistilled: true,
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void upsertMcpTool({
    required String toolName,
    required String serverId,
    required String deliveryMode,
    required String description,
    required String inputSchemaJson,
    required List<int> embeddingF32,
    required int enabled,
  }) {
    _db.execute(
      '''INSERT INTO mcp_tools_catalog(tool_name, server_id, delivery_mode, description, input_schema_json, embedding_f32, enabled)
         VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT(tool_name) DO UPDATE SET
           delivery_mode = excluded.delivery_mode,
           description = excluded.description,
           input_schema_json = excluded.input_schema_json,
           embedding_f32 = excluded.embedding_f32,
           enabled = excluded.enabled''',
      [toolName, serverId, deliveryMode, description, inputSchemaJson, embeddingF32, enabled],
    );
  }

  /// Layer 2 ASR <2ms near-homophone hint: checks wrong_aliases and sliding-window pinyin Levenshtein <= 1.
  List<String> nearHomophoneHints(String transcript, String transcriptPinyinNorm) {
    final rows = _db.select('SELECT term, pinyin_norm, wrong_aliases FROM lexicon_entries');
    final hints = <String>[];
    for (final r in rows) {
      final term = r['term'] as String;
      if (transcript.contains(term)) continue;
      final aliases = (jsonDecode(r['wrong_aliases'] as String) as List<Object?>).cast<String>();
      var matched = false;
      for (final alias in aliases) {
        if (alias.isNotEmpty && transcript.contains(alias)) {
          hints.add('[ASR近音候选: "$alias" 可能指家庭词条 "$term"]');
          matched = true;
          break;
        }
      }
      if (!matched) {
        final targetPinyin = r['pinyin_norm'] as String;
        if (targetPinyin.isNotEmpty && _containsNearPinyin(transcriptPinyinNorm, targetPinyin)) {
          hints.add('[ASR近音候选: "$transcript" 可能指家庭词条 "$term"]');
        }
      }
    }
    return hints;
  }

  static bool _containsNearPinyin(String haystack, String needle) {
    if (haystack.isEmpty || needle.isEmpty) return false;
    if (haystack.contains(needle)) return true;
    final n = needle.length;
    if (haystack.length <= n + 1) {
      return _levenshtein(haystack, needle) <= 1;
    }
    for (var winLen = (n > 1 ? n - 1 : 1); winLen <= n + 1; winLen++) {
      if (winLen > haystack.length) continue;
      for (var i = 0; i <= haystack.length - winLen; i++) {
        if (_levenshtein(haystack.substring(i, i + winLen), needle) <= 1) {
          return true;
        }
      }
    }
    return false;
  }

  void enqueueMcpOutbox({
    required String jobId,
    required String toolName,
    required Map<String, Object?> args,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      '''INSERT OR IGNORE INTO mcp_outbox(job_id, tool_name, args_json, state, created_at_ms, updated_at_ms)
         VALUES (?, ?, ?, 'queued', ?, ?)''',
      [jobId, toolName, jsonEncode(args), ts, ts],
    );
  }

  List<Map<String, Object?>> queuedMcpOutbox() {
    final rows = _db.select("SELECT * FROM mcp_outbox WHERE state = 'queued' ORDER BY created_at_ms ASC");
    return [for (final r in rows) Map<String, Object?>.from(r)];
  }

  void updateMcpOutboxState(String jobId, String state, {String? resultSummary, int? nowMs}) {
    _db.execute(
      'UPDATE mcp_outbox SET state = ?, result_summary = COALESCE(?, result_summary), updated_at_ms = ? WHERE job_id = ?',
      [state, resultSummary, nowMs ?? DateTime.now().millisecondsSinceEpoch, jobId],
    );
  }

  void upsertSyncCursor({
    required String peerId,
    required int lastPulledSeq,
    required int lastPushedSeq,
    required int kbRevision,
    required int syncedAtMs,
  }) {
    _db.execute(
      '''INSERT INTO sync_cursors(peer_id, last_pulled_seq, last_pushed_seq, kb_revision, synced_at_ms)
         VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(peer_id) DO UPDATE SET
           last_pulled_seq = excluded.last_pulled_seq,
           last_pushed_seq = excluded.last_pushed_seq,
           kb_revision = excluded.kb_revision,
           synced_at_ms = excluded.synced_at_ms''',
      [peerId, lastPulledSeq, lastPushedSeq, kbRevision, syncedAtMs],
    );
  }

  Map<String, Object?>? getSyncCursor(String peerId) {
    final rows = _db.select('SELECT * FROM sync_cursors WHERE peer_id = ?', [peerId]);
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  /// Zeroes the SQLite WAL file and reclaims incremental pages after nightly sync.
  void checkpointAndVacuum() {
    _db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
    _db.execute('PRAGMA incremental_vacuum(500);');
  }

  /// Cold-start 5ms hygiene sweep: physically deletes orphan tmp/ShareInbox files older than 24h.
  static int sweepExpiredOrphans(Directory dir, {Duration maxAge = const Duration(hours: 24), DateTime? now}) {
    if (!dir.existsSync()) return 0;
    final cutoff = (now ?? DateTime.now()).subtract(maxAge);
    var deleted = 0;
    for (final entity in dir.listSync()) {
      if (entity is File) {
        final stat = entity.statSync();
        if (stat.modified.isBefore(cutoff)) {
          entity.deleteSync();
          deleted++;
        }
      }
    }
    return deleted;
  }

  static int _levenshtein(String a, String b) {
    if (a == b) return 0;
    if (a.isEmpty) return b.length;
    if (b.isEmpty) return a.length;
    final prev = List<int>.generate(b.length + 1, (i) => i);
    final curr = List<int>.filled(b.length + 1, 0);
    for (var i = 1; i <= a.length; i++) {
      curr[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        curr[j] = min(min(curr[j - 1] + 1, prev[j] + 1), prev[j - 1] + cost);
      }
      for (var j = 0; j <= b.length; j++) {
        prev[j] = curr[j];
      }
    }
    return prev[b.length];
  }

  static const _schemaSql = '''
CREATE TABLE IF NOT EXISTS raw_events (
    device_id       TEXT NOT NULL,
    seq             INTEGER NOT NULL,
    event_id        TEXT NOT NULL UNIQUE,
    scope           TEXT NOT NULL,
    kind            TEXT NOT NULL,
    payload_json    TEXT NOT NULL,
    created_at_ms   INTEGER NOT NULL,
    nas_acked       INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (device_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_raw_events_unacked ON raw_events(nas_acked, created_at_ms);

CREATE TABLE IF NOT EXISTS memory_cards (
    card_id             TEXT PRIMARY KEY,
    scope               TEXT NOT NULL,
    kind                TEXT NOT NULL,
    status              TEXT NOT NULL DEFAULT 'current',
    row_rev             INTEGER NOT NULL DEFAULT 1,
    current_basis_seq   INTEGER NOT NULL,
    title               TEXT NOT NULL,
    body_text           TEXT NOT NULL,
    keywords_json       TEXT NOT NULL,
    evidence_json       TEXT NOT NULL,
    pinned              INTEGER NOT NULL DEFAULT 0,
    expires_at_ms       INTEGER,
    updated_at_ms       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_memory_scope_status ON memory_cards(scope, status, expires_at_ms);

CREATE VIRTUAL TABLE IF NOT EXISTS memory_cards_fts USING fts5(
    card_id UNINDEXED,
    scope UNINDEXED,
    title,
    body_text,
    keywords_json,
    tokenize = 'unicode61'
);

CREATE TABLE IF NOT EXISTS lexicon_entries (
    term            TEXT PRIMARY KEY,
    scope           TEXT NOT NULL DEFAULT 'real:family',
    category        TEXT NOT NULL,
    pinyin_norm     TEXT NOT NULL,
    wrong_aliases   TEXT NOT NULL DEFAULT '[]',
    logit_boost     REAL NOT NULL DEFAULT 2.0,
    hit_count       INTEGER NOT NULL DEFAULT 1,
    updated_at_ms   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_lexicon_pinyin ON lexicon_entries(pinyin_norm);

CREATE TABLE IF NOT EXISTS face_anchors (
    anchor_id       TEXT PRIMARY KEY,
    person_id       TEXT NOT NULL,
    display_name    TEXT NOT NULL,
    age_stage_tag   TEXT,
    embedding_f32   BLOB NOT NULL,
    created_at_ms   INTEGER NOT NULL,
    active          INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS mcp_tools_catalog (
    tool_name           TEXT PRIMARY KEY,
    server_id           TEXT NOT NULL,
    delivery_mode       TEXT NOT NULL,
    description         TEXT NOT NULL,
    input_schema_json   TEXT NOT NULL,
    embedding_f32       BLOB NOT NULL,
    enabled             INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE IF NOT EXISTS mcp_outbox (
    job_id          TEXT PRIMARY KEY,
    tool_name       TEXT NOT NULL,
    args_json       TEXT NOT NULL,
    state           TEXT NOT NULL DEFAULT 'queued',
    result_summary  TEXT,
    created_at_ms   INTEGER NOT NULL,
    updated_at_ms   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_cursors (
    peer_id         TEXT PRIMARY KEY,
    last_pulled_seq INTEGER NOT NULL DEFAULT 0,
    last_pushed_seq INTEGER NOT NULL DEFAULT 0,
    kb_revision     INTEGER NOT NULL DEFAULT 0,
    synced_at_ms    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS device_seq_watermarks (
    device_id       TEXT PRIMARY KEY,
    last_seq        INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS operation_ledger (
    op_key          TEXT PRIMARY KEY,
    device_id       TEXT NOT NULL,
    scope           TEXT NOT NULL,
    card_id         TEXT NOT NULL,
    payload_hash    TEXT NOT NULL,
    outcome         TEXT NOT NULL DEFAULT 'applied',
    created_at_ms   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_operation_ledger_card ON operation_ledger(card_id);

CREATE TABLE IF NOT EXISTS local_chat_turns (
    turn_id         TEXT PRIMARY KEY,
    request_id      TEXT NOT NULL UNIQUE,
    session_id      TEXT NOT NULL,
    device_id       TEXT NOT NULL,
    scope           TEXT NOT NULL,
    read_scopes     TEXT NOT NULL,
    cloud_use       TEXT NOT NULL DEFAULT 'none',
    question        TEXT NOT NULL,
    reply           TEXT NOT NULL DEFAULT '',
    seq             INTEGER NOT NULL DEFAULT 0,
    tool_state      TEXT NOT NULL DEFAULT 'none',
    status          TEXT NOT NULL DEFAULT 'pending',
    updated_at_ms   INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_local_chat_turns_open
    ON local_chat_turns(device_id, scope)
    WHERE status IN ('pending', 'interrupted');
''';
}
