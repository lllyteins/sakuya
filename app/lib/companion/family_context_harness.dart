import 'dart:convert';

/// Thrown when even the current turn (after stale tool compaction & dropping older turns)
/// exceeds the Gemma 4 E2B local history estimate budget.
class FamilyContextBudgetExceededException implements Exception {
  const FamilyContextBudgetExceededException(this.estimatedTokens, this.budgetTokens);
  final int estimatedTokens;
  final int budgetTokens;

  String get code => 'context_too_long';

  @override
  String toString() => 'FamilyContextBudgetExceededException($estimatedTokens > $budgetTokens)';
}

/// Deterministic context budget & compaction harness for local Gemma 4 E2B (Issue #11 R5 §7).
/// - Reserves 6,000 tokens for template/system/tools/media/reply/margin out of 32,000 -> 26,000 history budget.
/// - Estimates tokens via `ceil(0.85 * cjk + other / 3.5)` + structured overhead.
/// - Truncates individual tool results to 4,800 characters.
/// - Above 22,000, first compacts stale tool results outside the most recent 16 messages.
/// - If still over 26,000, summarizes older complete turns into `<context_summary>`, then drops oldest turns.
/// - Never splits tool_use/tool_result pairs, always preserves the current turn's original question,
///   and never parses forged markers inside message text.
class FamilyContextHarness {
  static const int totalWindowTokens = 32000;
  static const int reservedTokens = 6000;
  static const int historyBudgetTokens = 26000;
  static const int staleToolCompactThreshold = 22000;
  static const int recentWindowMessages = 16;
  static const int maxToolResultChars = 4800;

  static final RegExp _cjkRegex = RegExp(r'[\u4E00-\u9FFF\u3400-\u4DBF\u3000-\u303F\uFF00-\uFFEF]');

  /// Rough token estimator (`ceil(0.85 * CJK + other / 3.5)`). Not a real tokenizer count.
  static int estimateTextTokens(String text) {
    if (text.isEmpty) return 0;
    var cjk = 0;
    for (final match in _cjkRegex.allMatches(text)) {
      cjk += match.end - match.start;
    }
    final other = text.length - cjk;
    return (0.85 * cjk + other / 3.5).ceil();
  }

  static int estimateMessageTokens(Map<String, Object?> message) {
    var tokens = 8; // role & framing overhead
    final content = message['content'];
    if (content is String) {
      tokens += estimateTextTokens(content);
    } else if (content is List) {
      for (final block in content) {
        if (block is! Map) continue;
        final type = block['type'];
        if (type == 'text' && block['text'] is String) {
          tokens += estimateTextTokens(block['text']! as String);
        } else if (type == 'tool_use') {
          tokens += 24 + estimateTextTokens((block['name'] as String?) ?? '');
          tokens += estimateTextTokens(jsonEncode(block['input'] ?? const {}));
        } else if (type == 'tool_result') {
          tokens += 20;
          final c = block['content'];
          tokens += estimateTextTokens(c is String ? c : jsonEncode(c ?? ''));
        } else if (type == 'image') {
          tokens += 512;
        } else if (type == 'audio') {
          tokens += 384;
        }
      }
    }
    return tokens;
  }

  static int estimateMessagesTokens(List<Map<String, Object?>> messages) {
    var sum = 0;
    for (final m in messages) {
      sum += estimateMessageTokens(m);
    }
    return sum;
  }

  /// Truncates a single tool result string to [maxToolResultChars].
  static String truncateToolResult(String raw) {
    if (raw.length <= maxToolResultChars) return raw;
    return '${raw.substring(0, maxToolResultChars)}\n[已截断，仅保留前 $maxToolResultChars 字符]';
  }

  /// Prepares [messages] (ending with the current user turn) to fit within [budgetTokens].
  /// Returns a new list without mutating the caller's maps.
  static List<Map<String, Object?>> prepare(
    List<Map<String, Object?>> messages, {
    int budgetTokens = historyBudgetTokens,
    int compactThreshold = staleToolCompactThreshold,
  }) {
    if (messages.isEmpty) return const [];

    // Deep-copy and clamp individual tool results first.
    var working = [for (final m in messages) _cloneMessage(m, clampToolResults: true)];
    if (estimateMessagesTokens(working) <= compactThreshold) {
      return working;
    }

    // Step 1: Compact stale tool_result blocks outside the most recent 16 messages.
    final cutoff = working.length - recentWindowMessages;
    if (cutoff > 0) {
      for (var i = 0; i < cutoff; i++) {
        working[i] = _compactToolResultsInMessage(working[i]);
      }
    }
    if (estimateMessagesTokens(working) <= budgetTokens) {
      return working;
    }

    // Step 2: Partition into atomic turns so tool_use/tool_result pairs are never split.
    final turns = _splitAtomicTurns(working);
    if (turns.length <= 1) {
      final total = estimateMessagesTokens(working);
      if (total > budgetTokens) {
        throw FamilyContextBudgetExceededException(total, budgetTokens);
      }
      return working;
    }

    // Keep the last turn (current question) intact; summarize older complete turns into <context_summary>.
    final currentTurn = turns.last;
    final olderTurns = turns.sublist(0, turns.length - 1);
    final summaryLines = <String>[];
    var keepFrom = 0;
    while (keepFrom < olderTurns.length) {
      final candidate = <Map<String, Object?>>[
        if (summaryLines.isNotEmpty)
          {
            'role': 'user',
            'content': '<context_summary>\n${summaryLines.join('\n')}\n</context_summary>',
          },
        for (var i = keepFrom; i < olderTurns.length; i++) ...olderTurns[i],
        ...currentTurn,
      ];
      if (estimateMessagesTokens(candidate) <= budgetTokens) {
        return candidate;
      }
      summaryLines.add(_summarizeTurn(olderTurns[keepFrom]));
      keepFrom += 1;
    }

    // Step 3: Even with all older turns summarized, check if summary + currentTurn fits.
    final withSummary = <Map<String, Object?>>[
      if (summaryLines.isNotEmpty)
        {
          'role': 'user',
          'content': '<context_summary>\n${summaryLines.join('\n')}\n</context_summary>',
        },
      ...currentTurn,
    ];
    if (estimateMessagesTokens(withSummary) <= budgetTokens) {
      return withSummary;
    }

    // Step 4: Drop oldest summarized turns / drop summary entirely, keeping currentTurn intact.
    while (summaryLines.isNotEmpty) {
      summaryLines.removeAt(0);
      final candidate = <Map<String, Object?>>[
        if (summaryLines.isNotEmpty)
          {
            'role': 'user',
            'content': '<context_summary>\n${summaryLines.join('\n')}\n</context_summary>',
          },
        ...currentTurn,
      ];
      if (estimateMessagesTokens(candidate) <= budgetTokens) {
        return candidate;
      }
    }

    final currentTokens = estimateMessagesTokens(currentTurn);
    if (currentTokens > budgetTokens) {
      throw FamilyContextBudgetExceededException(currentTokens, budgetTokens);
    }
    return currentTurn;
  }

  /// Splits messages into complete user-initiated turns without splitting tool_use/tool_result pairs.
  static List<List<Map<String, Object?>>> _splitAtomicTurns(List<Map<String, Object?>> messages) {
    final turns = <List<Map<String, Object?>>>[];
    var current = <Map<String, Object?>>[];
    for (final m in messages) {
      final isPlainUser = m['role'] == 'user' && !_hasToolResult(m);
      if (isPlainUser && current.isNotEmpty) {
        turns.add(current);
        current = <Map<String, Object?>>[];
      }
      current.add(m);
    }
    if (current.isNotEmpty) turns.add(current);
    return turns;
  }

  static bool _hasToolResult(Map<String, Object?> msg) {
    final content = msg['content'];
    if (content is! List) return false;
    return content.any((b) => b is Map && b['type'] == 'tool_result');
  }

  static String _summarizeTurn(List<Map<String, Object?>> turn) {
    final buf = StringBuffer();
    for (final m in turn) {
      final role = m['role'] as String? ?? '';
      final text = _extractPlainText(m).replaceAll('\n', ' ').trim();
      if (text.isEmpty) continue;
      final clipped = text.length > 120 ? '${text.substring(0, 120)}…' : text;
      if (buf.isNotEmpty) buf.write(' | ');
      buf.write('$role: $clipped');
    }
    return buf.isEmpty ? '[已压缩较早对话轮次]' : buf.toString();
  }

  static String _extractPlainText(Map<String, Object?> m) {
    final content = m['content'];
    if (content is String) return content;
    if (content is List) {
      final parts = <String>[];
      for (final b in content) {
        if (b is Map && b['type'] == 'text' && b['text'] is String) {
          parts.add(b['text']! as String);
        }
      }
      return parts.join(' ');
    }
    return '';
  }

  static Map<String, Object?> _cloneMessage(Map<String, Object?> m, {required bool clampToolResults}) {
    final content = m['content'];
    if (content is List) {
      final nextBlocks = <Object?>[];
      for (final b in content) {
        if (b is Map) {
          final copy = Map<String, Object?>.from(b);
          if (clampToolResults && copy['type'] == 'tool_result' && copy['content'] is String) {
            copy['content'] = truncateToolResult(copy['content']! as String);
          }
          nextBlocks.add(copy);
        } else {
          nextBlocks.add(b);
        }
      }
      return {...m, 'content': nextBlocks};
    }
    return Map<String, Object?>.from(m);
  }

  static Map<String, Object?> _compactToolResultsInMessage(Map<String, Object?> m) {
    final content = m['content'];
    if (content is! List) return m;
    var changed = false;
    final nextBlocks = <Object?>[];
    for (final b in content) {
      if (b is Map && b['type'] == 'tool_result') {
        changed = true;
        final copy = Map<String, Object?>.from(b);
        copy['content'] = '[历史工具结果已压缩]';
        nextBlocks.add(copy);
      } else {
        nextBlocks.add(b);
      }
    }
    return changed ? {...m, 'content': nextBlocks} : m;
  }
}

/// Formats up to 4 recalled KB cards within 800 characters on whole-line boundaries,
/// attached as a prefix to the current user question rather than rewriting the system prompt.
String formatFamilyRecallPrefix(List<Map<String, Object?>> cards, {int maxCards = 4, int maxChars = 800}) {
  if (cards.isEmpty) return '';
  final lines = <String>['[本机家庭记忆召回]'];
  var totalLen = lines.first.length;
  var count = 0;
  for (final card in cards) {
    if (count >= maxCards) break;
    final scope = (card['scope'] as String?) ?? 'real:family';
    final title = ((card['title'] as String?) ?? '').replaceAll('\n', ' ').trim();
    final body = ((card['body_text'] as String?) ?? '').replaceAll('\n', ' ').trim();
    if (title.isEmpty && body.isEmpty) continue;
    final line = '- [$scope] ${title.isNotEmpty ? '$title：' : ''}$body';
    if (totalLen + 1 + line.length > maxChars) {
      if (count == 0) {
        final avail = maxChars - totalLen - 2;
        if (avail > 10) {
          lines.add('${line.substring(0, avail)}…');
          count += 1;
        }
      }
      break;
    }
    lines.add(line);
    totalLen += 1 + line.length;
    count += 1;
  }
  if (count == 0) return '';
  return '${lines.join('\n')}\n\n';
}
