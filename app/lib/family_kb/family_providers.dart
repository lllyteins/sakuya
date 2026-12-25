import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../mcp_outbox/mcp_outbox_router.dart';
import '../network/endpoint_resolver.dart';
import '../state/family_presets.dart';
import 'family_kb_store.dart';
import 'family_sync_client.dart';
import 'media_lru_cache.dart';

/// Active device role preset (defaults to husband standard; wife switches to [FamilyDevicePreset.wifeSimple]).
final familyDevicePresetProvider = Provider<FamilyDevicePreset>((ref) => FamilyDevicePreset.husbandStandard);

/// Local SQLite family knowledge base (`real:family` / `real:husband` / `real:wife`).
/// Override with a persistent app-support path in `main.dart`.
final familyKbStoreProvider = Provider<FamilyKbStore>((ref) {
  final store = FamilyKbStore.open(':memory:');
  ref.onDispose(store.close);
  return store;
});

/// Configured LAN / Tailscale NAS hub endpoints.
final nasEndpointConfigProvider = Provider<({Uri? lanUri, Uri? tailscaleUri, String bearerToken})>(
  (ref) => (lanUri: null, tailscaleUri: null, bearerToken: ''),
);

final endpointResolverProvider = Provider<EndpointResolver>((ref) {
  final cfg = ref.watch(nasEndpointConfigProvider);
  return EndpointResolver(staticLanUri: cfg.lanUri, tailscaleUri: cfg.tailscaleUri);
});

final familySyncClientProvider = Provider<FamilySyncClient>((ref) {
  final preset = ref.watch(familyDevicePresetProvider);
  final cfg = ref.watch(nasEndpointConfigProvider);
  final store = ref.watch(familyKbStoreProvider);
  final resolver = ref.watch(endpointResolverProvider);
  return FamilySyncClient(
    store: store,
    resolver: resolver,
    deviceId: preset.deviceId,
    bearerToken: cfg.bearerToken,
    scopes: preset.scopes,
  );
});

final mcpOutboxRouterProvider = Provider<McpOutboxRouter>((ref) {
  return McpOutboxRouter(store: ref.watch(familyKbStoreProvider));
});

final mediaLruCacheProvider = Provider<MediaLruCache>((ref) {
  final dir = Directory('${Directory.systemTemp.path}/familypocket_media_lru');
  return MediaLruCache(directory: dir);
});
