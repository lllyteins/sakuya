import 'dart:math';

import '../family_kb/family_kb_store.dart';

class McpCatalogTool {
  const McpCatalogTool({
    required this.toolName,
    required this.serverId,
    required this.deliveryMode,
    required this.description,
    required this.inputSchemaJson,
    required this.embedding,
  });

  final String toolName;
  final String serverId;
  final String deliveryMode;
  final String description;
  final String inputSchemaJson;
  final List<double> embedding;

  bool get isQueueable => deliveryMode == 'nas_queueable';
}

/// Selects Top-K (default 3) relevant NAS MCP tool schemas via cosine similarity and
/// queues `nas_queueable` invocations into `mcp_outbox` whenever the phone is away from home Wi-Fi.
class McpOutboxRouter {
  McpOutboxRouter({required this.store});

  final FamilyKbStore store;

  static List<McpCatalogTool> selectTopK(
    List<double> queryEmbedding,
    List<McpCatalogTool> catalog, {
    int k = 3,
  }) {
    if (catalog.isEmpty || k <= 0) return const [];
    final scored = <(McpCatalogTool, double)>[
      for (final tool in catalog) (tool, _cosine(queryEmbedding, tool.embedding)),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final item in scored.take(k)) item.$1];
  }

  /// Queues a `nas_queueable` tool call locally and returns the updated dock banner label.
  String queueOfflineCall({
    required String jobId,
    required String toolName,
    required Map<String, Object?> args,
  }) {
    store.enqueueMcpOutbox(jobId: jobId, toolName: toolName, args: args);
    final count = store.queuedMcpOutbox().length;
    return '待回家同步执行 ($count)';
  }

  static double _cosine(List<double> a, List<double> b) {
    final len = min(a.length, b.length);
    if (len == 0) return 0;
    var dot = 0.0;
    var na = 0.0;
    var nb = 0.0;
    for (var i = 0; i < len; i++) {
      dot += a[i] * b[i];
      na += a[i] * a[i];
      nb += b[i] * b[i];
    }
    if (na == 0 || nb == 0) return 0;
    return dot / (sqrt(na) * sqrt(nb));
  }
}
