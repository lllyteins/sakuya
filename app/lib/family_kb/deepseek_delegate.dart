import 'dart:convert';

import 'package:http/http.dart' as http;

/// Cloud DeepSeek API delegation over Anthropic Messages wire (`https://api.deepseek.com/anthropic`),
/// enabling server-side `deepseek_web_search` / `deepseek_read_url` and stripping `thinking` blocks
/// before handing clean prose back to the local model or UI.
class DeepSeekDelegate {
  DeepSeekDelegate({
    required this.apiKey,
    this.baseUrl = 'https://api.deepseek.com/anthropic',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String baseUrl;
  final http.Client _http;

  Future<String> askOnline({
    required String query,
    bool needDeepThink = false,
    bool allowWebSearch = true,
  }) async {
    final model = needDeepThink ? 'deepseek-reasoner' : 'deepseek-flash';
    final uri = Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/v1/messages');
    final resp = await _http.post(
      uri,
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
      },
      body: jsonEncode({
        'model': model,
        'max_tokens': 1024,
        if (allowWebSearch)
          'tools': const [
            {'type': 'deepseek_web_search', 'name': 'deepseek_web_search'},
            {'type': 'deepseek_read_url', 'name': 'deepseek_read_url'},
          ],
        'messages': [
          {'role': 'user', 'content': query},
        ],
      }),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw StateError('DeepSeek API error HTTP ${resp.statusCode}');
    }
    return extractCleanText(jsonDecode(resp.body) as Map<String, Object?>);
  }

  /// Strips `thinking` / `redacted_thinking` blocks so reasoning traces never pollute local context.
  static String extractCleanText(Map<String, Object?> anthropicResponse) {
    final blocks = anthropicResponse['content'] as List<Object?>? ?? const [];
    final buf = StringBuffer();
    for (final raw in blocks) {
      if (raw is! Map) continue;
      if (raw['type'] == 'text' && raw['text'] is String) {
        buf.write(raw['text']);
      }
    }
    return buf.toString().trim();
  }
}
