import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/mlx_providers.dart';
import 'package:dsh_app/mlx/mlx_slot_arbiter.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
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
  test('standalone iOS Tavern defaults to local Gemma 4 E2B and only uses cloud Flash on explicit deepSeekFlashOptIn', () async {
    const status = MlxStatus(
      loopbackPort: 54321,
      loopbackToken: 'local-secret',
      activeBrainSlot: 'gemma4_e2b',
      asrLoaded: false,
      ttsLoaded: false,
      memoryFootprintMb: 2500,
      thermalLevel: 'nominal',
      inferenceWired: true,
    );

    // Default (deepSeekFlashOptIn == false): local Gemma with zero cloud auxiliary.
    final localCfg = tavernModelConfig(
      const TavernSettings(),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: true,
      online: true,
      allowCloudAuxiliary: true,
      standaloneIos: true,
    );
    expect(localCfg.isLocalGemma, isTrue);
    expect(localCfg.baseUrl, 'http://127.0.0.1:54321/v1');
    expect(localCfg.model, 'gemma4_e2b');
    expect(localCfg.deepseek, isFalse);
    expect(localCfg.auxiliary, isNull);
    expect(localCfg.allowCloudAuxiliary, isFalse);
    expect(localCfg.deferAuxiliary, isTrue);
    expect(await localCfg.apiKey(), 'local-secret');

    // When local Gemma is not ready (e.g. unwired or missing weights), stays local pending with null key (never routes to cloud).
    final pendingCfg = tavernModelConfig(
      const TavernSettings(),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: false,
      standaloneIos: true,
    );
    expect(pendingCfg.isLocalGemma, isTrue);
    expect(await pendingCfg.apiKey(), isNull);
    expect(pendingCfg.deferAuxiliary, isTrue);

    // Explicit deepSeekFlashOptIn == true selects DeepSeek V4.1 Flash (`deepseek-flash` on /beta).
    final cloudCfg = tavernModelConfig(
      const TavernSettings(deepSeekFlashOptIn: true),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      localGemmaReady: true,
      online: true,
      allowCloudAuxiliary: true,
      standaloneIos: true,
    );
    expect(cloudCfg.isLocalGemma, isFalse);
    expect(cloudCfg.baseUrl, tavernDeepSeekFlashBaseUrl);
    expect(cloudCfg.model, 'deepseek-flash');
    expect(cloudCfg.deepseek, isTrue);
    expect(cloudCfg.allowCloudAuxiliary, isTrue);
    expect(cloudCfg.deferAuxiliary, isFalse);
    expect(await cloudCfg.apiKey(), 'sk-ds-key');
  });

  test('CompanionMind.onDeviceGemma4 never implicitly switches to cloud on thermal throttling', () {
    final local = CompanionMind.onDeviceGemma4(loopbackPort: 51234, loopbackToken: 'tok');
    expect(local.isTrustedLocalGemma, isTrue);
    expect(local.effectiveForThermal('nominal', deepSeekApiKey: 'sk-1', allowCloudFallback: true).provider, 'mlx_local');
    expect(local.effectiveForThermal('serious', deepSeekApiKey: 'sk-1', allowCloudFallback: true).provider, 'mlx_local');
    expect(local.effectiveForThermal('critical', deepSeekApiKey: 'sk-1', allowCloudFallback: true).provider, 'mlx_local');
  });

  test('MlxSlotArbiter loads single Gemma 4 E2B once and does not reload when switching assistant <-> tavern', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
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
          'memoryFootprintMb': 2500,
          'thermalLevel': 'nominal',
          'inferenceWired': true,
        };
      }
      if (call.method == 'switchBrainSlot') {
        switchCalls.add(call.arguments);
        activeSlot = (call.arguments as Map)['slot'] as String? ?? 'none';
        return {'ok': true, 'loadMs': 1, 'code': 'ok'};
      }
      return null;
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null),
    );
    final root = Directory.systemTemp.createTempSync('gemma-single-slot-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    final container = ProviderContainer(
      overrides: [
        familyStorageRootProvider.overrideWithValue(root),
        familyGemma4ModelReadyProvider.overrideWithValue(true),
        tavernChannelKeysProvider.overrideWithValue(_EmptyChannelKeys()),
      ],
    );
    addTearDown(container.dispose);
    container.read(appModeLaunchedProvider.notifier).mark();
    final arbiter = container.read(mlxSlotArbiterProvider.notifier);
    await container.read(mlxStatusProvider.future);
    await arbiter.reconcile();
    expect(switchCalls.length, 1);

    // Switching from assistant to tavern and back must NOT reload Gemma 4 E2B!
    container.read(currentAppModeProvider.notifier).setCurrent(AppMode.tavern);
    await arbiter.reconcile();
    container.read(currentAppModeProvider.notifier).setCurrent(AppMode.work);
    await arbiter.reconcile();
    expect(switchCalls.length, 1);
  });

  test('standalone iOS Tavern needs no DeepSeek key when using local Gemma, requires key when deepSeekFlashOptIn is true', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer(
      overrides: [
        standaloneIosProvider.overrideWithValue(true),
        tavernChannelKeysProvider.overrideWithValue(_EmptyChannelKeys()),
      ],
    );
    addTearDown(container.dispose);
    expect(container.read(tavernNeedsKeyProvider), isFalse);

    await container.read(tavernSettingsProvider.notifier).setDeepSeekFlashOptIn(true);
    expect(container.read(tavernNeedsKeyProvider), isTrue);
  });
}
