part of 'family_kb_store.dart';

/// Monotonic cloud-usage level for a local chat turn: `none < delegate < web`.
enum LocalChatCloudUse {
  none(0),
  delegate(1),
  web(2);

  const LocalChatCloudUse(this.rank);
  final int rank;

  static LocalChatCloudUse parse(Object? raw) => switch (raw) {
    'delegate' || 1 => LocalChatCloudUse.delegate,
    'web' || 2 => LocalChatCloudUse.web,
    _ => LocalChatCloudUse.none,
  };
}

class LocalChatTurnRecord {
  const LocalChatTurnRecord({
    required this.turnId,
    required this.requestId,
    required this.sessionId,
    required this.deviceId,
    required this.scope,
    required this.readScopes,
    required this.cloudUse,
    required this.question,
    required this.reply,
    required this.seq,
    required this.toolState,
    required this.status,
    required this.updatedAtMs,
  });

  final String turnId;
  final String requestId;
  final String sessionId;
  final String deviceId;
  final String scope;
  final List<String> readScopes;
  final LocalChatCloudUse cloudUse;
  final String question;
  final String reply;
  final int seq;
  final String toolState;
  final String status;
  final int updatedAtMs;

  bool get isEmptyFailure => status == 'failed' && reply.isEmpty && toolState == 'none';

  factory LocalChatTurnRecord.fromRow(Map<String, Object?> row) {
    final rawScopes = row['read_scopes']?.toString() ?? '[]';
    var parsedScopes = <String>[];
    try {
      final decoded = jsonDecode(rawScopes);
      if (decoded is List) {
        parsedScopes = decoded.map((e) => e.toString()).toList()..sort();
      }
    } catch (_) {}
    return LocalChatTurnRecord(
      turnId: row['turn_id']?.toString() ?? '',
      requestId: row['request_id']?.toString() ?? '',
      sessionId: row['session_id']?.toString() ?? '',
      deviceId: row['device_id']?.toString() ?? '',
      scope: row['scope']?.toString() ?? '',
      readScopes: parsedScopes,
      cloudUse: LocalChatCloudUse.parse(row['cloud_use']),
      question: row['question']?.toString() ?? '',
      reply: row['reply']?.toString() ?? '',
      seq: (row['seq'] as num?)?.toInt() ?? int.tryParse(row['seq']?.toString() ?? '') ?? 0,
      toolState: row['tool_state']?.toString() ?? 'none',
      status: row['status']?.toString() ?? 'pending',
      updatedAtMs: (row['updated_at_ms'] as num?)?.toInt() ?? int.tryParse(row['updated_at_ms']?.toString() ?? '') ?? 0,
    );
  }
}

extension FamilyChatJournal on FamilyKbStore {
  static String _encodeSortedScopes(Iterable<String> scopes) {
    final list = scopes.toSet().toList()..sort();
    return jsonEncode(list);
  }

  /// Persists a new `pending` turn BEFORE dispatching to local or cloud inference.
  /// If [replaceEmptyFailedTurnId] is provided, atomically removes that failed turn
  /// ONLY if it belongs to the same `(deviceId, scope)` and has empty reply & `tool_state='none'`.
  LocalChatTurnRecord createLocalChatTurn({
    required String turnId,
    required String requestId,
    required String sessionId,
    required String deviceId,
    required String scope,
    required Iterable<String> readScopes,
    required String question,
    LocalChatCloudUse cloudUse = LocalChatCloudUse.none,
    String? replaceEmptyFailedTurnId,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final authorized = FamilyKbStore.authorizedScopesForDevice(deviceId, allowedScopes: readScopes);
    if (!authorized.contains(scope)) {
      throw StateError('scope_not_authorized');
    }
    final encodedScopes = _encodeSortedScopes(authorized);
    _db.execute('BEGIN IMMEDIATE');
    try {
      if (replaceEmptyFailedTurnId != null && replaceEmptyFailedTurnId.isNotEmpty) {
        _db.execute(
          '''DELETE FROM local_chat_turns
             WHERE turn_id = ? AND device_id = ? AND scope = ?
               AND status = 'failed' AND reply = '' AND tool_state = 'none' ''',
          [replaceEmptyFailedTurnId, deviceId, scope],
        );
      }
      _db.execute(
        '''INSERT INTO local_chat_turns(
             turn_id, request_id, session_id, device_id, scope, read_scopes,
             cloud_use, question, reply, seq, tool_state, status, updated_at_ms
           ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '', 0, 'none', 'pending', ?)''',
        [turnId, requestId, sessionId, deviceId, scope, encodedScopes, cloudUse.name, question, ts],
      );
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return getLocalChatTurn(turnId)!;
  }

  LocalChatTurnRecord? getLocalChatTurn(String turnId) {
    final rows = _db.select('SELECT * FROM local_chat_turns WHERE turn_id = ?', [turnId]);
    return rows.isEmpty ? null : LocalChatTurnRecord.fromRow(Map<String, Object?>.from(rows.first));
  }

  /// CAS progress update guarded by `(turn_id, request_id, seq, status='pending')`.
  /// Advances `seq` by 1 ONLY when `updatedRows == 1`; `cloudUse` can only escalate (`none < delegate < web`).
  int? saveLocalChatTurnProgress({
    required String turnId,
    required String requestId,
    required int expectedSeq,
    required String reply,
    LocalChatCloudUse? cloudUse,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final nextSeq = expectedSeq + 1;
    if (cloudUse != null) {
      final existing = getLocalChatTurn(turnId);
      if (existing == null || existing.requestId != requestId || existing.seq != expectedSeq || existing.status != 'pending') {
        return null;
      }
      final effectiveCloud = cloudUse.rank > existing.cloudUse.rank ? cloudUse : existing.cloudUse;
      _db.execute(
        '''UPDATE local_chat_turns
           SET reply = ?, cloud_use = ?, seq = ?, updated_at_ms = ?
           WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' ''',
        [reply, effectiveCloud.name, nextSeq, ts, turnId, requestId, expectedSeq],
      );
    } else {
      _db.execute(
        '''UPDATE local_chat_turns
           SET reply = ?, seq = ?, updated_at_ms = ?
           WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' ''',
        [reply, nextSeq, ts, turnId, requestId, expectedSeq],
      );
    }
    return _db.updatedRows == 1 ? nextSeq : null;
  }

  /// Transitions `tool_state` (`pending` before tool execution, `returned` after) with CAS check.
  int? updateLocalChatTurnToolState({
    required String turnId,
    required String requestId,
    required int expectedSeq,
    required String toolState,
    int? nowMs,
  }) {
    if (toolState != 'none' && toolState != 'pending' && toolState != 'returned') {
      throw ArgumentError.value(toolState, 'toolState');
    }
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final nextSeq = expectedSeq + 1;
    _db.execute(
      '''UPDATE local_chat_turns
         SET tool_state = ?, seq = ?, updated_at_ms = ?
         WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' ''',
      [toolState, nextSeq, ts, turnId, requestId, expectedSeq],
    );
    return _db.updatedRows == 1 ? nextSeq : null;
  }

  /// Commits a turn as `complete`. Refuses if `tool_state == 'pending'`!
  bool completeLocalChatTurn({
    required String turnId,
    required String requestId,
    required int expectedSeq,
    required String reply,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      '''UPDATE local_chat_turns
         SET reply = ?, seq = ?, status = 'complete', updated_at_ms = ?
         WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' AND tool_state != 'pending' ''',
      [reply, expectedSeq + 1, ts, turnId, requestId, expectedSeq],
    );
    return _db.updatedRows == 1;
  }

  /// Marks a pending turn as `failed` or `interrupted` while preserving partial reply & tool_state.
  bool finalizeFailedLocalChatTurn({
    required String turnId,
    required String requestId,
    required int expectedSeq,
    required String status,
    String? reply,
    int? nowMs,
  }) {
    if (status != 'failed' && status != 'interrupted') {
      throw ArgumentError.value(status, 'status');
    }
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (reply != null) {
      _db.execute(
        '''UPDATE local_chat_turns
           SET reply = ?, seq = ?, status = ?, updated_at_ms = ?
           WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' ''',
        [reply, expectedSeq + 1, status, ts, turnId, requestId, expectedSeq],
      );
    } else {
      _db.execute(
        '''UPDATE local_chat_turns
           SET seq = ?, status = ?, updated_at_ms = ?
           WHERE turn_id = ? AND request_id = ? AND seq = ? AND status = 'pending' ''',
        [expectedSeq + 1, status, ts, turnId, requestId, expectedSeq],
      );
    }
    return _db.updatedRows == 1;
  }

  /// Returns recoverable `pending`/`interrupted` turns ONLY when `device_id`, `scope`,
  /// sorted `read_scopes` match exactly and `cloud_use` is still permitted.
  List<LocalChatTurnRecord> recoverableLocalChatTurns({
    required String deviceId,
    required String scope,
    required Iterable<String> readScopes,
    required bool allowDelegate,
    required bool allowWeb,
  }) {
    final authorized = FamilyKbStore.authorizedScopesForDevice(deviceId, allowedScopes: readScopes);
    if (!authorized.contains(scope)) return const [];
    final expectedReadScopes = _encodeSortedScopes(authorized);
    final rows = _db.select(
      '''SELECT * FROM local_chat_turns
         WHERE device_id = ? AND scope = ? AND read_scopes = ?
           AND status IN ('pending', 'interrupted')
         ORDER BY updated_at_ms DESC''',
      [deviceId, scope, expectedReadScopes],
    );
    final out = <LocalChatTurnRecord>[];
    for (final row in rows) {
      final rec = LocalChatTurnRecord.fromRow(Map<String, Object?>.from(row));
      if (rec.cloudUse == LocalChatCloudUse.delegate && !allowDelegate) continue;
      if (rec.cloudUse == LocalChatCloudUse.web && (!allowDelegate || !allowWeb)) continue;
      out.add(rec);
    }
    return out;
  }

  /// Discards a recovered or failed local chat turn.
  void discardLocalChatTurn(String turnId, {String? deviceId}) {
    if (deviceId != null) {
      _db.execute('DELETE FROM local_chat_turns WHERE turn_id = ? AND device_id = ?', [turnId, deviceId]);
    } else {
      _db.execute('DELETE FROM local_chat_turns WHERE turn_id = ?', [turnId]);
    }
  }
}
