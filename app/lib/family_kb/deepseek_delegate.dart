import 'dart:convert';

import 'package:http/http.dart' as http;

class WebSearchResultItem {
  const WebSearchResultItem({
    required this.title,
    required this.snippet,
    required this.url,
    this.date,
  });

  final String title;
  final String snippet;
  final String url;
  final String? date;
}

/// Cloud DeepSeek API delegation over Anthropic Messages wire (`https://api.deepseek.com/anthropic`)
/// plus direct `/v1/tools/search` web lookup for real-time weather verification.
class DeepSeekDelegate {
  DeepSeekDelegate({
    required this.apiKey,
    this.baseUrl = 'https://api.deepseek.com/anthropic',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String baseUrl;
  final http.Client _http;

  Uri _toolsSearchUri() {
    final parsed = Uri.parse(baseUrl);
    return Uri(
      scheme: parsed.scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: '/v1/tools/search',
    );
  }

  /// Direct POST `/v1/tools/search` sending only the normalized query and `count: 5`.
  /// Parses `type: text` / `results: [{title, snippet, url, date}]`.
  Future<List<WebSearchResultItem>> searchWeb({
    required String query,
    int count = 5,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || apiKey.trim().isEmpty) return const [];
    final resp = await _http.post(
      _toolsSearchUri(),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $apiKey',
        'x-api-key': apiKey,
      },
      body: jsonEncode({
        'query': trimmed,
        'count': count,
      }),
    );
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw StateError('DeepSeek search error HTTP ${resp.statusCode}');
    }
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    return parseSearchResults(decoded);
  }

  static List<WebSearchResultItem> parseSearchResults(Object? decoded) {
    if (decoded is! Map) return const [];
    List<Object?>? rawList;
    if (decoded['results'] is List) {
      rawList = decoded['results'] as List<Object?>;
    } else if (decoded['type'] == 'text' && decoded['text'] is String) {
      try {
        final inner = jsonDecode(decoded['text']! as String);
        if (inner is Map && inner['results'] is List) {
          rawList = inner['results'] as List<Object?>;
        }
      } catch (_) {}
    } else if (decoded['content'] is List) {
      for (final block in decoded['content'] as List<Object?>) {
        if (block is Map && block['type'] == 'text' && block['text'] is String) {
          try {
            final inner = jsonDecode(block['text']! as String);
            if (inner is Map && inner['results'] is List) {
              rawList = inner['results'] as List<Object?>;
              break;
            }
          } catch (_) {}
        }
      }
    }
    if (rawList == null) return const [];
    final out = <WebSearchResultItem>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final title = (raw['title'] as String?)?.trim() ?? '';
      final snippet = (raw['snippet'] as String?)?.trim() ?? '';
      final url = (raw['url'] as String?)?.trim() ?? '';
      final date = (raw['date'] as String?)?.trim();
      if (title.isEmpty || snippet.isEmpty || url.isEmpty) continue;
      final parsedUri = Uri.tryParse(url);
      if (parsedUri == null ||
          (parsedUri.scheme != 'http' && parsedUri.scheme != 'https') ||
          parsedUri.host.isEmpty ||
          parsedUri.userInfo.isNotEmpty) {
        continue;
      }
      out.add(WebSearchResultItem(
        title: title,
        snippet: snippet,
        url: url,
        date: (date != null && date.isNotEmpty) ? date : null,
      ));
    }
    return out;
  }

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
