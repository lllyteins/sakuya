import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/tavern/tavern_channels.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:flutter_test/flutter_test.dart';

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
  test('tavernModelConfig binds main to local Gemma 4 E2B and auxiliary to cloud deepseek-flash', () async {
    const status = MlxStatus(
      loopbackPort: 54321,
      loopbackToken: 'local-secret',
      activeBrainSlot: 'gemma4_e2b',
      asrLoaded: false,
      ttsLoaded: true,
      memoryFootprintMb: 3680,
      thermalLevel: 'nominal',
    );
    final cfg = tavernModelConfig(
      const TavernSettings(),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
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
      const TavernSettings(),
      appKey: () => 'sk-ds-key',
      keys: _EmptyChannelKeys(),
      localMlx: status,
      online: false,
    );
    expect(offlineCfg.auxiliary, isNull);
  });

  test('CompanionMind.onDeviceQwen35 falls back to deepseek-flash on serious/critical thermal', () {
    final local = CompanionMind.onDeviceQwen35(loopbackPort: 51234, loopbackToken: 'tok');
    expect(local.effectiveForThermal('nominal', deepSeekApiKey: 'sk-1').provider, 'mlx_local');
    final cooled = local.effectiveForThermal('serious', deepSeekApiKey: 'sk-1');
    expect(cooled.provider, 'deepseek');
    expect(cooled.model, 'deepseek-flash');
  });
}
