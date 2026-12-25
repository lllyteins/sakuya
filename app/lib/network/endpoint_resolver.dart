import 'dart:async';
import 'dart:io';

/// Resolves the active FamilyPocket NAS hub endpoint in strict priority order:
/// 1) Bonjour/mDNS discovered LAN host (`_familyai._tcp.local.`)
/// 2) Configured static LAN IP fallback
/// 3) Optional Tailscale URL (reserved for zero-code remote upgrade)
class EndpointResolver {
  EndpointResolver({
    this.mdnsDiscoveredUri,
    this.staticLanUri,
    this.tailscaleUri,
    Future<bool> Function(Uri uri)? probe,
  }) : _probe = probe ?? _defaultProbe;

  Uri? mdnsDiscoveredUri;
  Uri? staticLanUri;
  Uri? tailscaleUri;
  final Future<bool> Function(Uri uri) _probe;

  List<Uri> get candidates => [
    if (mdnsDiscoveredUri != null) mdnsDiscoveredUri!,
    if (staticLanUri != null) staticLanUri!,
    if (tailscaleUri != null) tailscaleUri!,
  ];

  Future<Uri?> resolve() async {
    for (final uri in candidates) {
      if (await _probe(uri)) return uri;
    }
    return null;
  }

  static Future<bool> _defaultProbe(Uri baseUri) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(baseUri.resolve('/healthz'));
      final resp = await req.close().timeout(const Duration(seconds: 2));
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}
