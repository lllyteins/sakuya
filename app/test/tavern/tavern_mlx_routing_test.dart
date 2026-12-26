import 'dart:io';

import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/mlx_providers.dart';
import 'package:dsh_app/mlx/mlx_slot_arbiter.dart';
import 'package:dsh_app/state/app_mode_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/tavern/tavern_channels.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _EmptyChannelKeys implements TavernChannelKeys {
  @override
  Future<void> delete(String id) async {}

  @override
  Future<String?> read(String id) async => null;

  @override
  Future<Map<String, String>> readHeaders(String id) async => const {};

  @override
  Future<void> write(String id, String key) async {}

  @override
  Future<void> writeHeaders(String id, Map<String, String> headers) async {}
}

void main() {
  test('tavernModelConfig binds main to local Gemma 4 E2B only with explicit opt-in, active slot and verified weights', () async {
    const status = MlxStatus(
      loopbackPort: 54321,
      loopbackToken: 'local-secret',
      activeBrainSlot: 'gemma4_e2b',
      asrLoaded: false,
      ttsLoaded: true,
      memoryFootprintMb: 3680,
      thermalLevel: 'nominal',
      inferenceWired: true,
    );
    const localSettings = TavernSettings(preferLocalGemma: true);
    final cfg = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: true,
      online: true,
    );
    expect(cfg.baseUrl, 'http://127.0.0.1:54321/v1');
    expect(cfg.model, 'gemma4_e2b');
    expect(cfg.deepseek, isFalse);
    expect(await cfg.apiKey(), 'local-secret');

    expect(cfg.auxiliary, isNotNull);
    expect(cfg.auxiliary!.model, 'deepseek-flash');
    expect(cfg.auxiliary!.deepseek, isTrue);
    expect(cfg.auxiliary!.thinking, isFalse);
    expect(await cfg.auxiliary!.apiKey(), 'sk-ds-key');

    // Offline defers auxiliary model summarization.
    final offlineCfg = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: true,
      online: false,
    );
    expect(offlineCfg.auxiliary, isNull);

    // Default Tavern settings never hijack cloud chat to the loopback stub.
    final defaultCfg = tavernModelConfig(
      const TavernSettings(),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: true,
    );
    expect(defaultCfg.baseUrl, 'https://api.deepseek.com');
    expect(defaultCfg.model, 'deepseek-flash');

    // Without verified weights or the active gemma4_e2b slot, stay on cloud.
    final noWeights = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: false,
    );
    expect(noWeights.baseUrl, 'https://api.deepseek.com');
    const inactive = MlxStatus(
      loopbackPort: 54321,
      loopbackToken: 'local-secret',
      activeBrainSlot: 'none',
      asrLoaded: false,
      ttsLoaded: false,
      memoryFootprintMb: 0,
      thermalLevel: 'nominal',
      inferenceWired: true,
    );
    final wrongSlot = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: inactive,
      localGemmaReady: true,
    );
    expect(wrongSlot.baseUrl, 'https://api.deepseek.com');

    // Unwired native inference (loopback still returns 503) keeps cloud fallback.
    const unwired = MlxStatus(
      loopbackPort: 54321,
      loopbackToken: 'local-secret',
      activeBrainSlot: 'gemma4_e2b',
      asrLoaded: false,
      ttsLoaded: false,
      memoryFootprintMb: 3680,
      thermalLevel: 'nominal',
      inferenceWired: false,
    );
    final unwiredCfg = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: unwired,
      localGemmaReady: true,
    );
    expect(unwiredCfg.baseUrl, 'https://api.deepseek.com');
  });

  test('CompanionMind.onDeviceQwen35 falls back to deepseek-flash on serious/critical thermal only when authorized', () {
    final local = CompanionMind.onDeviceQwen35(loopbackPort: 51234, loopbackToken: 'tok');
    expect(local.effectiveForThermal('nominal', deepSeekApiKey: 'sk-1', allowCloudFallback: true).provider, 'mlx_local');
    expect(local.effectiveForThermal('serious', deepSeekApiKey: 'sk-1').provider, 'mlx_local');
    final cooled = local.effectiveForThermal('serious', deepSeekApiKey: 'sk-1', allowCloudFallback: true);
    expect(cooled.provider, 'deepseek');
    expect(cooled.model, 'deepseek-flash');
  });

  test('local Gemma preference alone never switches slots; arbiter owns Tavern transitions', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('dsh/mlx');
    final calls = <MethodCall>[];
    var activeSlot = 'none';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': activeSlot,
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 100,
          'thermalLevel': 'nominal',
          'inferenceWired': true,
        };
      }
      if (call.method == 'switchBrainSlot') {
        activeSlot = (call.arguments as Map)['slot'] as String? ?? 'none';
        return {'ok': true, 'loadMs': 1};
      }
      return null;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final root = Directory.systemTemp.createTempSync('tavern-slot-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    for (final modelId in [mlxGemma4E2bModelId, mlxQwen35ModelId]) {
      final dir = mlxModelDirectory(root, modelId)..createSync(recursive: true);
      File('${dir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"test"}');
      File('${dir.path}${Platform.pathSeparator}model.safetensors').writeAsBytesSync(const [1, 2, 3]);
    }

    final container = ProviderContainer(
      overrides: [
        familyStorageRootProvider.overrideWithValue(root),
        tavernChannelKeysProvider.overrideWithValue(_EmptyChannelKeys()),
      ],
    );
    addTearDown(container.dispose);
    container.read(appModeLaunchedProvider.notifier).mark();
    final settings = container.read(tavernSettingsProvider.notifier);
    final preferQwen = container.read(familyPreferOnDeviceProvider.notifier);
    final arbiter = container.read(mlxSlotArbiterProvider.notifier);
    await container.read(mlxStatusProvider.future);
    await arbiter.reconcile();
    expect(calls.where((c) => c.method == 'switchBrainSlot'), isEmpty);

    // Persisting the Tavern preference does not switch native slots by itself.
    await settings.setPreferLocalGemma(true);
    expect(container.read(tavernSettingsProvider).preferLocalGemma, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((c) => c.method == 'switchBrainSlot'), isEmpty);

    // Entering Tavern loads the verified Gemma slot.
    container.read(currentAppModeProvider.notifier).setCurrent(AppMode.tavern);
    await arbiter.reconcile();
    expect(
      calls.where((c) => c.method == 'switchBrainSlot').map((c) => c.arguments),
      [
        {'slot': 'gemma4_e2b', 'modelPath': mlxModelDirectory(root, mlxGemma4E2bModelId).path},
      ],
    );

    // Leaving Tavern restores Qwen when the on-device companion preference is on.
    await preferQwen.set(true);
    final beforeLeave = calls.where((c) => c.method == 'switchBrainSlot').length;
    container.read(currentAppModeProvider.notifier).setCurrent(AppMode.work);
    await arbiter.reconcile();
    expect(
      calls.where((c) => c.method == 'switchBrainSlot').skip(beforeLeave).map((c) => c.arguments),
      [
        {'slot': 'qwen35_4b', 'modelPath': mlxModelDirectory(root, mlxQwen35ModelId).path},
      ],
    );

    // Turning the Qwen preference off releases the managed slot.
    await preferQwen.set(false);
    await arbiter.reconcile();
    expect(calls.lastWhere((c) => c.method == 'switchBrainSlot').arguments, {'slot': 'none'});
  });

  test('startup with both local preferences enabled activates only Tavern Gemma', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({
      'family_prefer_on_device': true,
      TavernSettingsController.preferLocalGemmaKey: true,
    });
    const channel = MethodChannel('dsh/mlx');
    final switchCalls = <Object?>[];
    var activeSlot = 'none';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': activeSlot,
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 100,
          'thermalLevel': 'nominal',
          'inferenceWired': true,
        };
      }
      if (call.method == 'switchBrainSlot') {
        switchCalls.add(call.arguments);
        activeSlot = (call.arguments as Map)['slot'] as String? ?? 'none';
        return {'ok': true, 'loadMs': 1};
      }
      return null;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final root = Directory.systemTemp.createTempSync('tavern-startup-slot-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    for (final modelId in [mlxGemma4E2bModelId, mlxQwen35ModelId]) {
      final dir = mlxModelDirectory(root, modelId)..createSync(recursive: true);
      File('${dir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"test"}');
      File('${dir.path}${Platform.pathSeparator}model.safetensors').writeAsBytesSync(const [1, 2, 3]);
    }
    final container = ProviderContainer(
      overrides: [
        familyStorageRootProvider.overrideWithValue(root),
        tavernChannelKeysProvider.overrideWithValue(_EmptyChannelKeys()),
      ],
    );
    addTearDown(container.dispose);
    container.read(currentAppModeProvider.notifier).setCurrent(AppMode.tavern);
    container.read(appModeLaunchedProvider.notifier).mark();
    // Both controllers load concurrently on cold start without touching the native slot.
    container.read(familyPreferOnDeviceProvider);
    container.read(tavernSettingsProvider);
    await pumpEventQueue();
    expect(container.read(familyPreferOnDeviceProvider), isTrue);
    expect(container.read(tavernSettingsProvider).preferLocalGemma, isTrue);
    expect(switchCalls, isEmpty);

    final arbiter = container.read(mlxSlotArbiterProvider.notifier);
    await arbiter.reconcile();
    await pumpEventQueue();
    await arbiter.reconcile();
    expect(switchCalls, [
      {'slot': 'gemma4_e2b', 'modelPath': mlxModelDirectory(root, mlxGemma4E2bModelId).path},
    ]);
  });

  test('keyless offline local Gemma route needs no DeepSeek key', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({TavernSettingsController.preferLocalGemmaKey: true});
    const channel = MethodChannel('dsh/mlx');
    var wired = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': wired ? 'gemma4_e2b' : 'none',
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 3680,
          'thermalLevel': 'nominal',
          'inferenceWired': wired,
        };
      }
      return null;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final root = Directory.systemTemp.createTempSync('tavern-keyless-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    for (final modelId in [mlxGemma4E2bModelId]) {
      final dir = mlxModelDirectory(root, modelId)..createSync(recursive: true);
      File('${dir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"gemma4"}');
      File('${dir.path}${Platform.pathSeparator}model.safetensors').writeAsBytesSync(const [1, 2, 3]);
    }
    final container = ProviderContainer(
      overrides: [
        familyStorageRootProvider.overrideWithValue(root),
        tavernChannelKeysProvider.overrideWithValue(_EmptyChannelKeys()),
      ],
    );
    addTearDown(container.dispose);
    container.read(settingsProvider);
    container.read(tavernSettingsProvider);
    await pumpEventQueue();
    await container.read(mlxStatusProvider.future);
    expect(container.read(tavernSettingsProvider).preferLocalGemma, isTrue);
    expect(container.read(tavernNeedsKeyProvider), isFalse);
    final cfg = tavernModelConfig(
      container.read(tavernSettingsProvider),
      appKey: () => '',
      keys: _EmptyChannelKeys(),
      localMlx: container.read(mlxStatusProvider).asData?.value,
      localGemmaReady: true,
      online: false,
    );
    expect(cfg.baseUrl, 'http://127.0.0.1:51234/v1');
    expect(cfg.auxiliary, isNull);

    // An unwired loopback still requires the cloud key.
    wired = false;
    container.invalidate(mlxStatusProvider);
    await container.read(mlxStatusProvider.future);
    expect(container.read(tavernNeedsKeyProvider), isTrue);
  });

}
