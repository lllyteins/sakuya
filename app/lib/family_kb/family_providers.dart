import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_mind.dart';
import '../mcp_outbox/mcp_outbox_router.dart';
import '../mlx/mlx_channel.dart';
import '../mlx/mlx_models.dart';
import '../mlx/mlx_providers.dart';
import '../network/endpoint_resolver.dart';
import '../secrets/secure_storage.dart';
import '../state/family_presets.dart';
import '../state/settings_state.dart';
import 'deepseek_delegate.dart';
import 'family_kb_store.dart';
import 'family_sync_client.dart';
import 'local_kb_distiller.dart';
import 'media_lru_cache.dart';

/// Application-support root used for persistent FamilyPocket data (overridden in `main.dart`).
final familyStorageRootProvider = Provider<Directory?>((ref) => null);

enum FamilyPresetLoadStatus { loading, ready, failed }

/// Tracks whether the persisted device member identity has finished loading.
/// UI must NOT query or render private memory cards until this is [FamilyPresetLoadStatus.ready].
final familyDevicePresetStatusProvider =
    NotifierProvider<FamilyDevicePresetStatusController, FamilyPresetLoadStatus>(
  FamilyDevicePresetStatusController.new,
);

class FamilyDevicePresetStatusController extends Notifier<FamilyPresetLoadStatus> {
  @override
  FamilyPresetLoadStatus build() => FamilyPresetLoadStatus.loading;

  void setStatus(FamilyPresetLoadStatus next) {
    if (state != next) state = next;
  }
}

/// Active device role preset (defaults to husband standard; wife switches to [FamilyDevicePreset.wifeSimple]).
final familyDevicePresetProvider = NotifierProvider<FamilyDevicePresetController, FamilyDevicePreset>(
  FamilyDevicePresetController.new,
);

class FamilyDevicePresetController extends Notifier<FamilyDevicePreset> {
  static const prefsKey = 'family_device_preset';

  late Future<void> _loaded;
  int _mutationEpoch = 0;
  Future<void> get ready => _loaded;

  @override
  FamilyDevicePreset build() {
    _mutationEpoch = 0;
    _loaded = _load();
    return FamilyDevicePreset.husbandStandard;
  }

  Future<void> _load() async {
    final loadEpoch = _mutationEpoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted || _mutationEpoch != loadEpoch) return;
      final id = prefs.getString(prefsKey);
      final next = id == FamilyDevicePreset.wifeSimple.deviceId
          ? FamilyDevicePreset.wifeSimple
          : FamilyDevicePreset.husbandStandard;
      if (next.deviceId != state.deviceId) state = next;
      ref.read(familyDevicePresetStatusProvider.notifier).setStatus(FamilyPresetLoadStatus.ready);
    } catch (_) {
      if (!ref.mounted || _mutationEpoch != loadEpoch) return;
      ref.read(familyDevicePresetStatusProvider.notifier).setStatus(FamilyPresetLoadStatus.failed);
    }
  }

  Future<void> select(FamilyDevicePreset preset) async {
    _mutationEpoch += 1;
    state = preset;
    ref.read(familyDevicePresetStatusProvider.notifier).setStatus(FamilyPresetLoadStatus.ready);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, preset.deviceId);
    } catch (_) {
      // Kept for this run only.
    }
  }
}

/// Local SQLite family knowledge base (`real:family` / `real:husband` / `real:wife`).
/// Override with a persistent app-support path in `main.dart`.
final familyKbStoreProvider = Provider<FamilyKbStore>((ref) {
  final store = FamilyKbStore.open(':memory:');
  ref.onDispose(store.close);
  return store;
});

typedef NasEndpointConfig = ({
  Uri? lanUri,
  Uri? tailscaleUri,
  String bearerToken,
  bool autoDiscoverLan,
});

/// True only when the user has explicitly paired a NAS endpoint or opted into
/// automatic LAN Bonjour discovery. When false, the app stays in quiet
/// standalone mode with zero background LAN/mDNS probes or sync errors.
bool isNasPaired(NasEndpointConfig cfg) =>
    cfg.lanUri != null || cfg.tailscaleUri != null || cfg.autoDiscoverLan;

/// Parse and validate a NAS base URL (scheme defaults to http; credentials/queries are rejected).
Uri? normalizeNasUrl(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  final withScheme = trimmed.contains('://') ? trimmed : 'http://$trimmed';
  final parsed = Uri.tryParse(withScheme);
  if (parsed == null || (parsed.scheme != 'http' && parsed.scheme != 'https') || parsed.host.isEmpty) {
    throw const FormatException('NAS URL must start with http:// or https:// and include a host');
  }
  if (parsed.userInfo.isNotEmpty) {
    throw const FormatException('NAS URL must not contain credentials');
  }
  final path = parsed.path == '/' ? '' : parsed.path.replaceAll(RegExp(r'/+$'), '');
  return Uri(scheme: parsed.scheme, host: parsed.host, port: parsed.hasPort ? parsed.port : null, path: path);
}

/// Configured LAN / Tailscale NAS hub endpoints. Persisted in preferences; the bearer token stays in secure storage.
final nasEndpointConfigProvider = NotifierProvider<NasEndpointConfigController, NasEndpointConfig>(
  NasEndpointConfigController.new,
);

class NasEndpointConfigController extends Notifier<NasEndpointConfig> {
  static const lanUrlKey = 'family_nas_lan_url';
  static const tailscaleUrlKey = 'family_nas_tailscale_url';
  static const autoDiscoverKey = 'family_nas_auto_discover';
  static const tokenKey = 'family_nas_bearer_token';
  static const _secure = AppSecureStorage();

  late Future<void> _loaded;
  Future<void> get ready => _loaded;

  @override
  NasEndpointConfig build() {
    _loaded = _load();
    return (lanUri: null, tailscaleUri: null, bearerToken: '', autoDiscoverLan: false);
  }

  static Uri? _tryParse(String? raw) {
    try {
      return normalizeNasUrl(raw);
    } on FormatException {
      return null;
    }
  }

  Future<void> _load() async {
    Uri? lan;
    Uri? tailscale;
    var autoDiscoverLan = false;
    var bearerToken = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      lan = _tryParse(prefs.getString(lanUrlKey));
      tailscale = _tryParse(prefs.getString(tailscaleUrlKey));
      autoDiscoverLan = prefs.getBool(autoDiscoverKey) ?? false;
    } catch (_) {
      // Unreadable preferences leave the endpoints unset.
    }
    try {
      bearerToken = (await _secure.read(key: tokenKey))?.trim() ?? '';
    } catch (_) {
      // Keychain unavailable: no token for this run.
    }
    if (ref.mounted) {
      state = (
        lanUri: lan,
        tailscaleUri: tailscale,
        bearerToken: bearerToken,
        autoDiscoverLan: autoDiscoverLan,
      );
    }
  }

  Future<void> save({
    required String lanUrl,
    required String tailscaleUrl,
    required String bearerToken,
    bool? autoDiscoverLan,
  }) async {
    final lan = normalizeNasUrl(lanUrl);
    final tailscale = normalizeNasUrl(tailscaleUrl);
    final token = bearerToken.trim();
    final discover = autoDiscoverLan ?? state.autoDiscoverLan;
    final prefs = await SharedPreferences.getInstance();
    if (lan == null) {
      await prefs.remove(lanUrlKey);
    } else {
      await prefs.setString(lanUrlKey, lan.toString());
    }
    if (tailscale == null) {
      await prefs.remove(tailscaleUrlKey);
    } else {
      await prefs.setString(tailscaleUrlKey, tailscale.toString());
    }
    await prefs.setBool(autoDiscoverKey, discover);
    try {
      if (token.isEmpty) {
        await _secure.delete(key: tokenKey);
      } else {
        await _secure.write(key: tokenKey, value: token);
      }
    } catch (_) {
      // Kept in memory for this run when the keychain is unavailable.
    }
    if (ref.mounted) {
      state = (
        lanUri: lan,
        tailscaleUri: tailscale,
        bearerToken: token,
        autoDiscoverLan: discover,
      );
    }
  }

  Future<void> setAutoDiscoverLan(bool enabled) async {
    state = (
      lanUri: state.lanUri,
      tailscaleUri: state.tailscaleUri,
      bearerToken: state.bearerToken,
      autoDiscoverLan: enabled,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(autoDiscoverKey, enabled);
    } catch (_) {
      // Kept for this run only.
    }
  }
}

final endpointResolverProvider = Provider<EndpointResolver>((ref) {
  final cfg = ref.watch(nasEndpointConfigProvider);
  return EndpointResolver(
    staticLanUri: cfg.lanUri,
    tailscaleUri: cfg.tailscaleUri,
    discover: cfg.autoDiscoverLan ? null : () async => null,
  );
});

final familySyncClientProvider = Provider<FamilySyncClient>((ref) {
  final preset = ref.watch(familyDevicePresetProvider);
  final cfg = ref.watch(nasEndpointConfigProvider);
  final store = ref.watch(familyKbStoreProvider);
  final resolver = ref.watch(endpointResolverProvider);
  final client = FamilySyncClient(
    store: store,
    resolver: resolver,
    deviceId: preset.deviceId,
    bearerToken: cfg.bearerToken,
    scopes: preset.scopes,
  );
  ref.onDispose(client.close);
  return client;
});

class FamilySyncState {
  const FamilySyncState({
    this.syncing = false,
    this.report,
    this.error,
    this.lastAttemptAt,
    this.lastSyncedAt,
  });

  final bool syncing;
  final FamilySyncReport? report;
  final String? error;
  final DateTime? lastAttemptAt;
  final DateTime? lastSyncedAt;

  bool get configured => report != null || lastAttemptAt != null;
}

/// Runs `FamilySyncClient.syncNow()` manually, on launch if already on home Wi-Fi,
/// and automatically whenever connectivity switches to Wi-Fi/Ethernet.
/// When no NAS is paired, stays completely quiet and falls back to on-device
/// [LocalKbDistiller] on nightly wakeups.
final familySyncControllerProvider = NotifierProvider<FamilySyncController, FamilySyncState>(
  FamilySyncController.new,
);

class FamilySyncController extends Notifier<FamilySyncState> {
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  StreamSubscription<Map<String, dynamic>>? _mlxEvents;

  @override
  FamilySyncState build() {
    ref.onDispose(() {
      unawaited(_connectivity?.cancel());
      unawaited(_mlxEvents?.cancel());
    });
    unawaited(_init());
    return const FamilySyncState();
  }

  Future<void> _init() async {
    try {
      _connectivity = Connectivity().onConnectivityChanged.listen((results) {
        if (ref.mounted && _isHomeNetwork(results)) unawaited(syncNow());
      }, onError: (Object _) {});
    } catch (_) {
      // No connectivity plugin (tests/desktop): manual sync and resume still work.
    }
    try {
      _mlxEvents = MlxChannel.events.listen((event) {
        if (ref.mounted && event['type'] == 'nightly_sync_due') {
          unawaited(_handleNightlyTrigger());
        }
      }, onError: (Object _) {});
    } catch (_) {
      // Non-iOS or missing native MLX channel: no nightly background trigger.
    }
    await syncIfHome();
  }

  Future<void> _handleNightlyTrigger() async {
    await ref.read(nasEndpointConfigProvider.notifier).ready;
    await ref.read(familyDevicePresetProvider.notifier).ready;
    if (!ref.mounted) return;
    if (!isNasPaired(ref.read(nasEndpointConfigProvider))) {
      try {
        await ref.read(localKbDistillerProvider).distillPendingLocally();
      } catch (_) {
        // Offline / loopback idle during background wake: retry next cycle.
      }
      return;
    }
    await syncNow();
  }

  static bool _isHomeNetwork(List<ConnectivityResult> results) =>
      results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);

  /// Sync when the current connection is Wi-Fi or Ethernet (used on launch/resume).
  Future<void> syncIfHome() async {
    try {
      final results = await Connectivity().checkConnectivity();
      if (ref.mounted && _isHomeNetwork(results)) await syncNow();
    } catch (_) {
      // Unavailable connectivity check: skip automatic sync.
    }
  }

  Future<FamilySyncReport?> syncNow() async {
    if (state.syncing) return state.report;
    await ref.read(nasEndpointConfigProvider.notifier).ready;
    await ref.read(familyDevicePresetProvider.notifier).ready;
    if (!ref.mounted) return null;
    if (!isNasPaired(ref.read(nasEndpointConfigProvider))) {
      return null;
    }
    state = FamilySyncState(
      syncing: true,
      report: state.report,
      lastAttemptAt: DateTime.now(),
      lastSyncedAt: state.lastSyncedAt,
    );
    try {
      final report = await ref.read(familySyncClientProvider).syncNow();
      if (!ref.mounted) return report;
      if (report != null) {
        ref.read(familyOutboxProvider.notifier).refresh();
        _maintainMediaCache();
      }
      state = FamilySyncState(
        report: report ?? state.report,
        lastAttemptAt: state.lastAttemptAt,
        lastSyncedAt: report != null ? DateTime.now() : state.lastSyncedAt,
      );
      return report;
    } catch (error) {
      if (ref.mounted) {
        state = FamilySyncState(
          report: state.report,
          error: '$error',
          lastAttemptAt: state.lastAttemptAt,
          lastSyncedAt: state.lastSyncedAt,
        );
      }
      return null;
    }
  }

  /// After a successful sync (Wi-Fi/resume or nightly BG task), enforce the
  /// 1 GB media LRU cap. Downgrading originals waits for a real thumbnail
  /// encoder and confirmed NAS CAS upload state.
  void _maintainMediaCache() {
    try {
      ref.read(mediaLruCacheProvider).enforceLruCap();
    } catch (_) {
      // Media cache maintenance must never fail family sync.
    }
  }
}

final mcpOutboxRouterProvider = Provider<McpOutboxRouter>((ref) {
  return McpOutboxRouter(store: ref.watch(familyKbStoreProvider));
});

/// Locally queued offline MCP jobs shown in the chat dock and refreshed after sync/queueing.
final familyOutboxProvider = NotifierProvider<FamilyOutboxController, List<Map<String, Object?>>>(
  FamilyOutboxController.new,
);

class FamilyOutboxController extends Notifier<List<Map<String, Object?>>> {
  @override
  List<Map<String, Object?>> build() {
    return List<Map<String, Object?>>.unmodifiable(
      ref.watch(familyKbStoreProvider).queuedMcpOutbox(),
    );
  }

  void refresh() {
    if (!ref.mounted) return;
    state = List<Map<String, Object?>>.unmodifiable(
      ref.read(familyKbStoreProvider).queuedMcpOutbox(),
    );
  }

  /// Queues a `nas_queueable` tool call through [McpOutboxRouter] and returns its dock banner label.
  String enqueue({
    required String jobId,
    required String toolName,
    required Map<String, Object?> args,
  }) {
    final label = ref.read(mcpOutboxRouterProvider).queueOfflineCall(
      jobId: jobId,
      toolName: toolName,
      args: args,
    );
    refresh();
    return label;
  }
}

final mediaLruCacheProvider = Provider<MediaLruCache>((ref) {
  final dir = Directory('${Directory.systemTemp.path}/familypocket_media_lru');
  return MediaLruCache(directory: dir);
});

/// Shared live MLX runtime snapshot for FamilyPocket's local Qwen3.5-4B route.
final familyMlxStatusProvider = mlxStatusProvider;

/// Canonical on-disk model id for the family companion's local Qwen3.5-4B weights.
const familyQwen35ModelId = mlxQwen35ModelId;
const familyGemma4ModelId = mlxGemma4E2bModelId;

/// True only when config.json and at least one non-empty safetensors shard have
/// landed under `<storage>/models/mlx-community/Qwen3.5-4B-4bit`.
bool hasVerifiedQwen35Model(Directory? root) {
  return hasVerifiedMlxModel(root, familyQwen35ModelId);
}

/// Whether the verified Qwen3.5-4B weights are present locally.
final familyQwen35ModelReadyProvider = Provider<bool>((ref) {
  return hasVerifiedQwen35Model(ref.watch(familyStorageRootProvider));
});

/// Whether the verified Gemma 4 E2B weights for local Tavern are on disk.
final familyGemma4ModelReadyProvider = Provider<bool>((ref) {
  return hasVerifiedMlxModel(ref.watch(familyStorageRootProvider), mlxGemma4E2bModelId);
});

/// On-device `CompanionMind` only when the local loopback gateway is up, the
/// Qwen3.5-4B slot is active, and its model files are verified on disk; null
/// otherwise so the companion falls back to the configured cloud mind.
final familyLocalMindProvider = Provider<CompanionMind?>((ref) {
  final status = ref.watch(familyMlxStatusProvider).asData?.value;
  if (status == null || !status.inferenceWired) return null;
  if (status.loopbackPort <= 0 || status.loopbackToken.isEmpty) return null;
  if (status.activeBrainSlot != 'qwen35_4b') return null;
  if (!ref.watch(familyQwen35ModelReadyProvider)) return null;
  return CompanionMind.onDeviceQwen35(
    loopbackPort: status.loopbackPort,
    loopbackToken: status.loopbackToken,
  );
});

/// Whether the daily companion prefers on-device Qwen3.5-4B over the configured cloud mind.
final familyPreferOnDeviceProvider = NotifierProvider<FamilyPreferOnDeviceController, bool>(
  FamilyPreferOnDeviceController.new,
);

class FamilyPreferOnDeviceController extends Notifier<bool> {
  static const prefsKey = 'family_prefer_on_device';

  @override
  bool build() {
    unawaited(_load());
    // Safe cloud default until native MLXLLM inference replaces the loopback stub.
    return false;
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getBool(prefsKey);
      if (stored != null && ref.mounted) state = stored;
    } catch (_) {
      // Keep the safe cloud default.
    }
  }

  Future<void> set(bool value) async {
    state = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefsKey, value);
    } catch (_) {
      // Kept for this run only.
    }
  }
}

/// Cloud DeepSeek delegation (web search / URL read); null without an API key.
final familyDeepSeekDelegateProvider = Provider<DeepSeekDelegate?>((ref) {
  final apiKey = ref.watch(settingsProvider.select((s) => s.apiKey)).trim();
  if (apiKey.isEmpty) return null;
  return DeepSeekDelegate(apiKey: apiKey);
});

/// Default on-disk `.voicepack` directory (overrides `mlxVoicepackPathProvider` in `main.dart`).
final familyVoicepackPathProvider = Provider<String?>((ref) {
  final root = ref.watch(familyStorageRootProvider);
  return root == null ? null : '${root.path}/voicepacks';
});
