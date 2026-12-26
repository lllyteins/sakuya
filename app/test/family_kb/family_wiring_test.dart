import 'dart:io';

import 'package:dsh_app/companion/companion_family_tools.dart';
import 'package:dsh_app/companion/companion_light.dart';
import 'package:dsh_app/companion/companion_mind.dart';
import 'package:dsh_app/family_kb/family_kb_store.dart';
import 'package:dsh_app/family_kb/family_providers.dart';
import 'package:dsh_app/mlx/mlx_channel.dart';
import 'package:dsh_app/mlx/mlx_models.dart';
import 'package:dsh_app/mlx/mlx_slot_arbiter.dart';
import 'package:dsh_app/network/endpoint_resolver.dart';
import 'package:dsh_app/state/app_mode_state.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

MlxStatus _mlxStatus(String activeSlot, {bool inferenceWired = true}) => MlxStatus(
  loopbackPort: 51234,
  loopbackToken: 'loopback-token',
  activeBrainSlot: activeSlot,
  asrLoaded: false,
  ttsLoaded: false,
  memoryFootprintMb: 120,
  thermalLevel: 'nominal',
  inferenceWired: inferenceWired,
);

Future<CompanionMind?> _localMindFor(Directory root, MlxStatus status) async {
  final container = ProviderContainer(
    overrides: [
      familyStorageRootProvider.overrideWithValue(root),
      familyMlxStatusProvider.overrideWith((ref) async => status),
    ],
  );
  addTearDown(container.dispose);
  await container.read(familyMlxStatusProvider.future);
  return container.read(familyLocalMindProvider);
}

void main() {
  test('normalizeNasUrl validates http(s) base URLs', () {
    expect(normalizeNasUrl(' 192.168.1.20:8090 '), Uri.parse('http://192.168.1.20:8090'));
    expect(normalizeNasUrl('https://nas.example/home/'), Uri.parse('https://nas.example/home'));
    expect(normalizeNasUrl(''), isNull);
    expect(() => normalizeNasUrl('ftp://nas'), throwsFormatException);
    expect(() => normalizeNasUrl('http://user:pass@nas'), throwsFormatException);
  });

  test('companion family tools search, record, queue MCP and delegate web lookup', () async {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    final queued = <String>[];
    String queueMcp({
      required String jobId,
      required String toolName,
      required Map<String, Object?> args,
    }) {
      queued.add(toolName);
      return '待回家同步执行 (1)';
    }

    Future<String> onlineLookup(String query, {bool? deep}) async => 'online:$query';

    final tools = companionFamilyKbTools(
      store: store,
      preset: FamilyDevicePreset.husbandStandard,
      isCurrent: () => true,
      queueMcp: queueMcp,
      onlineLookup: onlineLookup,
      now: () => DateTime.utc(2026, 12, 26, 8),
    );

    final record = tools.firstWhere((t) => t.definition.name == 'family_kb_record');
    final recorded = await record.execute(
      const CompanionAgentToolCall(
        id: 'call-1',
        name: 'family_kb_record',
        input: {'text': '宝宝今天吃了伊可新'},
      ),
    );
    expect(recorded.isError, isFalse);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 1);

    final forbidden = await record.execute(
      const CompanionAgentToolCall(
        id: 'call-2',
        name: 'family_kb_record',
        input: {'text': '私密内容', 'scope': 'real:wife'},
      ),
    );
    expect(forbidden.isError, isTrue);
    expect(store.rawEventCount(deviceId: 'dev_husband'), 1);

    final queue = tools.firstWhere((t) => t.definition.name == 'family_queue_mcp');
    final queuedResult = await queue.execute(
      const CompanionAgentToolCall(
        id: 'call-3',
        name: 'family_queue_mcp',
        input: {
          'tool_name': 'agy.dispatch_coding_task',
          'args': {'prompt': 'fix tests'},
        },
      ),
    );
    expect(queuedResult.isError, isFalse);
    expect(queued, ['agy.dispatch_coding_task']);

    final lookup = tools.firstWhere((t) => t.definition.name == 'family_web_lookup');
    final lookedUp = await lookup.execute(
      const CompanionAgentToolCall(
        id: 'call-4',
        name: 'family_web_lookup',
        input: {'query': 'weather'},
      ),
    );
    expect(lookedUp.isError, isFalse);
    expect(lookedUp.externalWebContent, isTrue);

    final search = tools.firstWhere((t) => t.definition.name == 'family_kb_search');
    final searched = await search.execute(
      const CompanionAgentToolCall(
        id: 'call-5',
        name: 'family_kb_search',
        input: {'query': '伊可新'},
      ),
    );
    expect(searched.isError, isFalse);
  });

  test('family outbox controller queues through the MCP router and refreshes', () {
    final store = FamilyKbStore.open(':memory:');
    addTearDown(store.close);
    final container = ProviderContainer(
      overrides: [familyKbStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    final label = container.read(familyOutboxProvider.notifier).enqueue(
      jobId: 'job-1',
      toolName: 'agy.dispatch_coding_task',
      args: {'prompt': 'fix build'},
    );
    expect(label, '待回家同步执行 (1)');
    expect(container.read(familyOutboxProvider), hasLength(1));
  });

  test('on-device companion defaults off and requires qwen35 slot plus verified model files', () async {
    final root = Directory.systemTemp.createTempSync('family-qwen-model-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final defaults = ProviderContainer(overrides: [familyStorageRootProvider.overrideWithValue(root)]);
    addTearDown(defaults.dispose);
    expect(defaults.read(familyPreferOnDeviceProvider), isFalse);

    // No model files yet, even with the correct active slot.
    expect(await _localMindFor(root, _mlxStatus('qwen35_4b')), isNull);

    final modelDir = Directory(
      [root.path, 'models', 'mlx-community', 'Qwen3.5-4B-4bit'].join(Platform.pathSeparator),
    )..createSync(recursive: true);
    File('${modelDir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"qwen"}');
    // Config alone or a zero-byte shard is not a complete download.
    expect(await _localMindFor(root, _mlxStatus('qwen35_4b')), isNull);
    final shard = File('${modelDir.path}${Platform.pathSeparator}model.safetensors')
      ..writeAsBytesSync(const []);
    expect(await _localMindFor(root, _mlxStatus('qwen35_4b')), isNull);
    shard.writeAsBytesSync(const [1, 2, 3, 4]);
    // Verified weights still require the Qwen slot to be active.
    expect(await _localMindFor(root, _mlxStatus('none')), isNull);
    expect(await _localMindFor(root, _mlxStatus('gemma4_e2b')), isNull);
    expect(await _localMindFor(root, _mlxStatus('qwen35_4b', inferenceWired: false)), isNull);
    final mind = await _localMindFor(root, _mlxStatus('qwen35_4b'));
    expect(mind, isNotNull);
    expect(mind!.provider, 'mlx_local');
    expect(mind.model, 'qwen35_4b');
    expect(mind.baseUrl, 'http://127.0.0.1:51234/anthropic');
  });

  test('EndpointResolver prefers Bonjour discovery over the static LAN endpoint', () async {
    final discovered = Uri.parse('http://192.168.1.50:8090');
    final staticLan = Uri.parse('http://192.168.1.20:8090');
    final probed = <Uri>[];
    final resolver = EndpointResolver(
      staticLanUri: staticLan,
      discover: () async => discovered,
      probe: (uri) async {
        probed.add(uri);
        return uri == discovered;
      },
    );
    expect(await resolver.resolve(), discovered);
    expect(resolver.candidates.first, discovered);
    expect(probed, [discovered]);

    final fallbackProbed = <Uri>[];
    final fallback = EndpointResolver(
      staticLanUri: staticLan,
      discover: () async => null,
      probe: (uri) async {
        fallbackProbed.add(uri);
        return uri == staticLan;
      },
    );
    expect(await fallback.resolve(), staticLan);
    expect(fallbackProbed, [staticLan]);
  });

  test('EndpointResolver clears a stale Bonjour endpoint and rediscovers once before static fallback', () async {
    final stale = Uri.parse('http://192.168.1.40:8090');
    final fresh = Uri.parse('http://192.168.1.50:8090');
    final staticLan = Uri.parse('http://192.168.1.20:8090');
    var discovers = 0;
    final probed = <Uri>[];
    final resolver = EndpointResolver(
      mdnsDiscoveredUri: stale,
      staticLanUri: staticLan,
      discover: () async {
        discovers++;
        return fresh;
      },
      probe: (uri) async {
        probed.add(uri);
        return uri == fresh;
      },
    );
    expect(await resolver.resolve(), fresh);
    expect(discovers, 1);
    expect(probed, [stale, fresh]);
    expect(resolver.mdnsDiscoveredUri, fresh);

    var fallbackDiscovers = 0;
    final fallbackProbed = <Uri>[];
    final fallback = EndpointResolver(
      mdnsDiscoveredUri: stale,
      staticLanUri: staticLan,
      discover: () async {
        fallbackDiscovers++;
        return null;
      },
      probe: (uri) async {
        fallbackProbed.add(uri);
        return uri == staticLan;
      },
    );
    expect(await fallback.resolve(), staticLan);
    expect(fallbackDiscovers, 1);
    expect(fallbackProbed, [stale, staticLan]);
    expect(fallback.mdnsDiscoveredUri, isNull);
  });

  test('hasVerifiedMlxModel verifies the Gemma 4 E2B model directory', () {
    final root = Directory.systemTemp.createTempSync('family-gemma-model-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final dir = mlxModelDirectory(root, mlxGemma4E2bModelId)..createSync(recursive: true);
    File('${dir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"gemma4"}');
    expect(hasVerifiedMlxModel(root, mlxGemma4E2bModelId), isFalse);
    File('${dir.path}${Platform.pathSeparator}model.safetensors').writeAsBytesSync(const [1, 2, 3]);
    expect(hasVerifiedMlxModel(root, mlxGemma4E2bModelId), isTrue);
  });

  test('family prefer-on-device persists without direct slot switch; arbiter owns qwen35', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('dsh/mlx');
    final calls = <MethodCall>[];
    var activeSlot = 'none';
    var wired = true;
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
          'inferenceWired': wired,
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
    final root = Directory.systemTemp.createTempSync('family-slot-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
      overrides: [familyStorageRootProvider.overrideWithValue(root)],
    );
    addTearDown(container.dispose);
    container.read(appModeLaunchedProvider.notifier).mark();
    final controller = container.read(familyPreferOnDeviceProvider.notifier);
    final arbiter = container.read(mlxSlotArbiterProvider.notifier);
    await container.read(familyMlxStatusProvider.future);
    await arbiter.reconcile();

    // Preference alone never touches the native slot, and unverified weights block loading.
    await controller.set(true);
    expect(container.read(familyPreferOnDeviceProvider), isTrue);
    await arbiter.reconcile();
    expect(calls.where((c) => c.method == 'switchBrainSlot'), isEmpty);

    final qwenDir = mlxModelDirectory(root, mlxQwen35ModelId)..createSync(recursive: true);
    File('${qwenDir.path}${Platform.pathSeparator}config.json').writeAsStringSync('{"model_type":"qwen"}');
    File('${qwenDir.path}${Platform.pathSeparator}model.safetensors').writeAsBytesSync(const [1, 2, 3]);
    container.invalidate(familyQwen35ModelReadyProvider);
    await arbiter.reconcile();
    expect(calls.lastWhere((c) => c.method == 'switchBrainSlot').arguments, {
      'slot': 'qwen35_4b',
      'modelPath': mlxModelDirectory(root, mlxQwen35ModelId).path,
    });

    await controller.set(false);
    await arbiter.reconcile();
    expect(calls.lastWhere((c) => c.method == 'switchBrainSlot').arguments, {'slot': 'none'});

    // Unwired inference never loads weights even with the preference and model present.
    final beforeWiredCheck = calls.where((c) => c.method == 'switchBrainSlot').length;
    wired = false;
    await controller.set(true);
    container.invalidate(familyQwen35ModelReadyProvider);
    await arbiter.reconcile();
    expect(calls.where((c) => c.method == 'switchBrainSlot').length, beforeWiredCheck);
  });
}
