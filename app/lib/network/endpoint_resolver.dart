import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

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
    Future<Uri?> Function()? discover,
    this.mdnsRetryInterval = const Duration(seconds: 30),
  }) : _probe = probe ?? _defaultProbe,
       _discover = discover ?? _defaultDiscover;

  Uri? mdnsDiscoveredUri;
  Uri? staticLanUri;
  Uri? tailscaleUri;
  final Future<bool> Function(Uri uri) _probe;
  final Future<Uri?> Function() _discover;
  final Duration mdnsRetryInterval;
  DateTime? _lastMdnsAttempt;

  List<Uri> get candidates => [
    ?mdnsDiscoveredUri,
    ?staticLanUri,
    ?tailscaleUri,
  ];

  Future<Uri?> resolve() async {
    await _ensureMdns();
    final discovered = mdnsDiscoveredUri;
    if (discovered != null) {
      if (await _probe(discovered)) return discovered;
      // A stale lease (e.g. NAS changed IP) invalidates the cached Bonjour
      // endpoint; re-run discovery once before falling back to static hosts.
      mdnsDiscoveredUri = null;
      _lastMdnsAttempt = null;
      await _ensureMdns();
      final retry = mdnsDiscoveredUri;
      if (retry != null && await _probe(retry)) return retry;
      mdnsDiscoveredUri = null;
    }
    for (final uri in [?staticLanUri, ?tailscaleUri]) {
      if (await _probe(uri)) return uri;
    }
    return null;
  }

  /// Runs Bonjour discovery once and caches the result; failed/empty attempts
  /// retry at most every [mdnsRetryInterval] so offline sync stays fast.
  Future<void> _ensureMdns() async {
    if (mdnsDiscoveredUri != null) return;
    final now = DateTime.now();
    if (_lastMdnsAttempt != null && now.difference(_lastMdnsAttempt!) < mdnsRetryInterval) {
      return;
    }
    _lastMdnsAttempt = now;
    try {
      final discovered = await _discover();
      if (discovered != null) mdnsDiscoveredUri = discovered;
    } catch (_) {
      // Missing native channel or network error: fall back to static endpoints.
    }
  }

  /// Native NWBrowser (`dsh/family` discoverNas) on iOS/macOS; no-op elsewhere.
  static Future<Uri?> _defaultDiscover() async {
    if (!Platform.isIOS && !Platform.isMacOS) return null;
    try {
      final raw = await const MethodChannel('dsh/family')
          .invokeMapMethod<String, Object?>('discoverNas')
          .timeout(const Duration(seconds: 4));
      final host = (raw?['host'] as String?)?.trim() ?? '';
      final port = (raw?['port'] as num?)?.toInt() ?? 0;
      if (host.isEmpty) return null;
      final normalizedHost = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
      return Uri(scheme: 'http', host: normalizedHost, port: port > 0 ? port : null);
    } catch (_) {
      return null;
    }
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
