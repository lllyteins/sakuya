import 'dart:io';

import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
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
    );
    final wrongSlot = tavernModelConfig(
      localSettings,
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: inactive,
      localGemmaReady: true,
    );
    expect(wrongSlot.baseUrl, 'https://api.deepseek.com');
  });

  test('CompanionMind.onDeviceQwen35 falls back to deepseek-flash on serious/critical thermal', () {
    final local = CompanionMind.onDeviceQwen35(loopbackPort: 51234, loopbackToken: 'tok');
    expect(local.effectiveForThermal('nominal', deepSeekApiKey: 'sk-1').provider, 'mlx_local');
    final cooled = local.effectiveForThermal('serious', deepSeekApiKey: 'sk-1');
    expect(cooled.provider, 'deepseek');
    expect(cooled.model, 'deepseek-flash');
  });

  test('Tavern local preference switches the exclusive brain slot and invalidates status', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('dsh/mlx');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': 'gemma4_e2b',
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 100,
          'thermalLevel': 'nominal',
        };
      }
      if (call.method == 'switchBrainSlot') return {'ok': true, 'loadMs': 1};
      return null;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final root = Directory.systemTemp.createTempSync('tavern-slot-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
      overrides: [familyStorageRootProvider.overrideWithValue(root)],
    );
    addTearDown(container.dispose);
    final controller = container.read(tavernSettingsProvider.notifier);
    await controller.setPreferLocalGemma(true);
    expect(container.read(tavernSettingsProvider).preferLocalGemma, isTrue);
    final onCall = calls.lastWhere((c) => c.method == 'switchBrainSlot');
    expect(onCall.arguments, {
      'slot': 'gemma4_e2b',
      'modelPath': mlxModelDirectoryForTest(root),
    });
    await controller.setPreferLocalGemma(false);
    expect(container.read(tavernSettingsProvider).preferLocalGemma, isFalse);
    final offCall = calls.lastWhere((c) => c.method == 'switchBrainSlot');
    expect(offCall.arguments, {'slot': 'none'});
  });
}

String mlxModelDirectoryForTest(Directory root) =>
    [root.path, 'models', 'mlx-community', 'gemma-4-e2b-it-4bit'].join(Platform.pathSeparator);
