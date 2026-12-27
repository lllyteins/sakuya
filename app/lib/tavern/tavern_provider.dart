// The app's one [Tavern]: the engine (packages/dsh_tavern) opened on
// `<app support>/tavern`. On standalone iOS, ONLY `tavern.deepSeekFlashOptIn == true`
// selects cloud DeepSeek V4.1 Flash (`deepseek-flash`); otherwise local Gemma 4 E2B
// is enforced with `isLocalGemma: true` and zero cloud auxiliary calls.

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../family_kb/family_cloud_permissions.dart';
import '../family_kb/family_providers.dart' show familyGemma4ModelReadyProvider;
import '../mlx/mlx_channel.dart';
import '../mlx/mlx_providers.dart';
import '../runtime/runtime_state.dart';
import '../state/settings_state.dart';
import '../usage/usage_stats.dart';
import 'deferred_tavern.dart';
import 'tavern_channels.dart';
import 'tavern_script_host.dart';
import 'tavern_settings.dart';

export '../mlx/mlx_providers.dart' show mlxStatusProvider;

const tavernLocalGemma4Model = 'gemma4_e2b';
const tavernDeepSeekFlashBaseUrl = 'https://api.deepseek.com/beta';

/// Invalidated after a global regex library edit. Cached floors follow it
/// without reading the editor's list of scripts and large replacement texts.
final tavernDisplayRulesProvider = Provider<Object>((ref) => Object());

final tavernProvider = Provider<Tavern>((ref) {
  final keys = ref.read(tavernChannelKeysProvider);
  TavernModelConfig currentRoute({MlxStatus? localMlx}) => tavernModelConfig(
    ref.read(tavernSettingsProvider),
    appKey: () => ref.read(settingsProvider).apiKey,
    keys: keys,
    localMlx: localMlx ?? ref.read(mlxStatusProvider).asData?.value,
    localGemmaReady: ref.read(familyGemma4ModelReadyProvider),
    allowCloudAuxiliary: ref.read(familyCloudPermissionsProvider).allowTavernAuxiliary,
    standaloneIos: ref.read(standaloneIosProvider),
  );

  final tavern = DeferredTavern(() async {
    final support = await getApplicationSupportDirectory();
    return TavernEngine.open(
      support,
      modelClient: TavernModelClient(
        activeRoute: () => currentRoute(),
        onUsageSettled: (report, {required partial}) {
          if (!ref.mounted) return;
          final fields = report?.fields;
          Object? read(String key) => switch (fields?[key]) {
            {'state': 'invalid'} => -1,
            {'state': 'reported', 'value': final int value} => value,
            _ => null,
          };
          ref.read(usageStatsProvider.notifier).tokenUsage(UsageTokenSource.tavern, {
            'inputTokens': read('prompt_tokens'),
            'outputTokens': read('completion_tokens'),
          }, partial: partial);
        },
      ),
    );
  }());
  ref.onDispose(tavern.close);
  void configure({MlxStatus? localMlx}) => tavern.configure(currentRoute(localMlx: localMlx));
  configure();
  ref.listen(tavernSettingsProvider, (_, _) => configure());
  ref.listen(standaloneIosProvider, (_, _) => configure());
  ref.listen(mlxStatusProvider, (_, next) {
    if (next.hasValue) configure(localMlx: next.value);
  });
  ref.listen(familyGemma4ModelReadyProvider, (_, _) => configure());
  ref.listen(familyCloudPermissionsProvider.select((p) => p.allowTavernAuxiliary), (_, _) {
    configure();
  });
  return tavern;
});

/// True when local Gemma 4 E2B is genuinely ready to serve requests on the loopback.
bool tavernLocalGemmaReady({
  required MlxStatus? localMlx,
  required bool localGemmaReady,
}) =>
    localGemmaReady &&
    localMlx != null &&
    localMlx.inferenceWired &&
    localMlx.loopbackPort > 0 &&
    localMlx.loopbackPort <= 65535 &&
    localMlx.loopbackToken.trim().isNotEmpty &&
    localMlx.activeBrainSlot == tavernLocalGemma4Model &&
    localMlx.safeModeTripped != tavernLocalGemma4Model &&
    localMlx.thermalLevel != 'critical';

/// Shared predicate for the keyless local Gemma 4 E2B route.
bool tavernLocalGemmaActive(
  TavernSettings settings, {
  required MlxStatus? localMlx,
  required bool localGemmaReady,
  bool standaloneIos = false,
}) {
  if (standaloneIos) {
    return !settings.deepSeekFlashOptIn && tavernLocalGemmaReady(localMlx: localMlx, localGemmaReady: localGemmaReady);
  }
  return settings.preferLocalGemma &&
      settings.activeChannel == null &&
      tavernLocalGemmaReady(localMlx: localMlx, localGemmaReady: localGemmaReady);
}

TavernModelConfig tavernModelConfig(
  TavernSettings settings, {
  required String Function() appKey,
  required TavernChannelKeys keys,
  MlxStatus? localMlx,
  bool localGemmaReady = false,
  bool online = true,
  bool allowCloudAuxiliary = false,
  bool standaloneIos = false,
}) {
  if (standaloneIos) {
    // On standalone iOS, ONLY explicit `deepSeekFlashOptIn == true` selects cloud Flash.
    if (settings.deepSeekFlashOptIn) {
      final canUseCloudAux = online && allowCloudAuxiliary && appKey().trim().isNotEmpty;
      return TavernModelConfig(
        apiKey: () async {
          final key = appKey().trim();
          return key.isEmpty ? null : key;
        },
        baseUrl: tavernDeepSeekFlashBaseUrl,
        model: tavernModels.first, // 'deepseek-flash'
        deepseek: true,
        thinking: false,
        headers: const {},
        isLocalGemma: false,
        allowCloudAuxiliary: canUseCloudAux,
        deferAuxiliary: !canUseCloudAux,
      );
    }
    // Otherwise ALWAYS local Gemma 4 E2B with zero cloud auxiliary calls.
    final ready = tavernLocalGemmaReady(localMlx: localMlx, localGemmaReady: localGemmaReady);
    if (ready && localMlx != null) {
      return TavernModelConfig(
        apiKey: () async => localMlx.loopbackToken,
        baseUrl: '${localMlx.loopbackBaseUrl}/v1',
        model: tavernLocalGemma4Model,
        deepseek: false,
        thinking: false,
        headers: const {},
        isLocalGemma: true,
        allowCloudAuxiliary: false,
        deferAuxiliary: true,
      );
    }
    // Waiting / pending local Gemma: credential lookup fails cleanly; never routes to port 0 or cloud.
    return TavernModelConfig(
      apiKey: () async => null,
      baseUrl: 'http://127.0.0.1:0/v1',
      model: tavernLocalGemma4Model,
      deepseek: false,
      thinking: false,
      headers: const {},
      isLocalGemma: true,
      allowCloudAuxiliary: false,
      deferAuxiliary: true,
    );
  }

  // Non-standalone platforms preserve existing multi-channel behavior.
  TavernModelConfig config(
    TavernChannel? channel,
    String model, {
    bool thinking = false,
    TavernModelConfig? auxiliary,
  }) => TavernModelConfig(
    apiKey: () async {
      final key = (channel == null ? appKey() : await keys.read(channel.id))?.trim();
      return key == null || key.isEmpty ? null : key;
    },
    baseUrl: channel?.baseUrl ?? tavernDeepSeekBaseUrl,
    model: model,
    deepseek: channel?.deepseek ?? true,
    thinking: thinking,
    headers: channel?.headers ?? const {},
    auxiliary: auxiliary,
  );

  if (localMlx != null && tavernLocalGemmaActive(settings, localMlx: localMlx, localGemmaReady: localGemmaReady)) {
    return TavernModelConfig(
      apiKey: () async => localMlx.loopbackToken,
      baseUrl: '${localMlx.loopbackBaseUrl}/v1',
      model: tavernLocalGemma4Model,
      deepseek: false,
      thinking: false,
      headers: const {},
      isLocalGemma: true,
      allowCloudAuxiliary: false,
      deferAuxiliary: true,
    );
  }

  final helper = settings.auxiliaryChannel;
  return config(
    settings.activeChannel,
    settings.activeModel,
    thinking: settings.thinking,
    auxiliary: switch (settings.auxiliary) {
      tavernAuxiliaryDeepSeek => config(null, tavernModels.first),
      _ when helper != null => config(helper, helper.model),
      _ => null,
    },
  );
}

final tavernScriptPagesProvider = Provider<TavernScriptPages>((ref) {
  ref.watch(tavernProvider);
  return TavernScriptPages(offline: () => ref.read(tavernSettingsProvider).islandOffline);
});

final tavernCharactersProvider = StreamProvider<List<TavernCharacter>>(
  (ref) => ref.watch(tavernProvider).watchCharacters(),
);

final tavernCharacterDetailProvider = FutureProvider.autoDispose.family<TavernCharacter?, String>((ref, id) {
  ref.watch(tavernCharactersProvider);
  return ref.watch(tavernProvider).character(id);
});

final tavernChatsProvider = StreamProvider.family<List<TavernChatSummary>, String?>(
  (ref, characterId) => ref.watch(tavernProvider).watchChats(characterId: characterId),
);

final tavernPersonasProvider = StreamProvider<List<TavernPersona>>((ref) => ref.watch(tavernProvider).watchPersonas());

final tavernPersonaSelectionProvider = FutureProvider.family<PersonaSelection, String?>((ref, chatId) {
  ref.watch(tavernPersonasProvider);
  return ref.watch(tavernProvider).personaSelection(chatId: chatId);
});

final tavernNeedsKeyProvider = Provider<bool>((ref) {
  final settings = ref.watch(tavernSettingsProvider);
  final standaloneIos = ref.watch(standaloneIosProvider);
  if (standaloneIos) {
    if (!settings.deepSeekFlashOptIn) return false;
    return !ref.watch(settingsProvider.select((s) => s.hasApiKey));
  }
  if (settings.activeChannel != null) return false;
  if (tavernLocalGemmaActive(
    settings,
    localMlx: ref.watch(mlxStatusProvider).asData?.value,
    localGemmaReady: ref.watch(familyGemma4ModelReadyProvider),
  )) {
    return false;
  }
  return !ref.watch(settingsProvider.select((s) => s.hasApiKey));
});
