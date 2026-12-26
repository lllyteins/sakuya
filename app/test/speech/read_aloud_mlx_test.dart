import 'dart:async';

import 'package:dsh_app/speech/read_aloud.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS MLX read-aloud stays playing until tts_progress done for the last chunk', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const mlx = MethodChannel('dsh/mlx');
    const events = EventChannel('dsh/mlx/events');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(mlx, (call) async {
      calls.add(call);
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': 'none',
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 0,
          'thermalLevel': 'nominal',
          'inferenceWired': true,
          'ttsWired': true,
        };
      }
      if (call.method == 'speakTtsChunk') return {'ok': true};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(mlx, null));
    final sink = StreamController<Object?>();
    var listened = 0;
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(
        onListen: (_, eventSink) {
          listened++;
          sink.stream.listen(eventSink.success);
        },
      ),
    );
    addTearDown(() async {
      messenger.setMockStreamHandler(events, null);
      await sink.close();
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(readAloudProvider.notifier);
    const text = '今天天气真不错啊，适合推着婴儿车去公园晒太阳！我们顺便带点温水和小毯子，防止起风着凉。';
    final chunks = chunkForStreamingTts(text);
    expect(chunks.length, greaterThan(1));
    final reading = controller.toggle('m1', text);
    await pumpEventQueue();
    expect(listened, 1);
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);
    expect(calls.where((c) => c.method == 'speakTtsChunk').length, chunks.length);

    // A done event for a non-final chunk must not clear the playing indicator.
    sink.add({'type': 'tts_progress', 'utteranceId': 'm1_0', 'state': 'done'});
    await pumpEventQueue();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);

    // Unrelated events are ignored too.
    sink.add({'type': 'tts_progress', 'utteranceId': 'm1_${chunks.length - 1}', 'state': 'first_audio'});
    await pumpEventQueue();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);

    sink.add({'type': 'tts_progress', 'utteranceId': 'm1_${chunks.length - 1}', 'state': 'done'});
    await reading;
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.idle);
  });

  test('iOS MLX read-aloud clears playing on any-chunk route-change interruption, rejected final chunk, and stop', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const mlx = MethodChannel('dsh/mlx');
    const events = EventChannel('dsh/mlx/events');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var rejectLastChunk = false;
    messenger.setMockMethodCallHandler(mlx, (call) async {
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': 'none',
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 0,
          'thermalLevel': 'nominal',
          'inferenceWired': true,
          'ttsWired': true,
        };
      }
      if (call.method == 'speakTtsChunk') {
        final args = call.arguments as Map<Object?, Object?>;
        final uid = args['utteranceId'] as String?;
        if (rejectLastChunk && uid == 'm3_1') return {'ok': false};
        return {'ok': true};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(mlx, null));
    final sink = StreamController<Object?>();
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, eventSink) => sink.stream.listen(eventSink.success)),
    );
    addTearDown(() async {
      messenger.setMockStreamHandler(events, null);
      await sink.close();
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(readAloudProvider.notifier);

    // Route-change interruption on chunk 0 of a multi-chunk reply clears playing immediately.
    const multiText = '今天天气真不错啊，适合推着婴儿车去公园晒太阳！我们顺便带点温水和小毯子，防止起风着凉。';
    final reading = controller.toggle('m2', multiText);
    await pumpEventQueue();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);
    sink.add({'type': 'tts_progress', 'utteranceId': 'm2_0', 'state': 'interrupted_route_change'});
    await reading;
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.idle);

    // If the final chunk returns ok: false, toggle waits for the last accepted chunk (m3_0), not m3_1.
    rejectLastChunk = true;
    final partial = controller.toggle('m3', multiText);
    await pumpEventQueue();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);
    sink.add({'type': 'tts_progress', 'utteranceId': 'm3_0', 'state': 'done'});
    await partial;
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.idle);
    rejectLastChunk = false;

    // stop() while waiting for native done also returns the state to idle.
    final again = controller.toggle('m2', '宝宝今天乖乖睡午觉了。');
    await pumpEventQueue();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.playing);
    controller.stop();
    await again;
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.idle);
  });

  test('iOS MLX read-aloud skips native stub when ttsWired is false', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const mlx = MethodChannel('dsh/mlx');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var speakCalled = 0;
    messenger.setMockMethodCallHandler(mlx, (call) async {
      if (call.method == 'getStatus') {
        return {
          'loopbackPort': 51234,
          'loopbackToken': 'local-token',
          'activeBrainSlot': 'none',
          'asrLoaded': false,
          'ttsLoaded': false,
          'memoryFootprintMb': 0,
          'thermalLevel': 'nominal',
          'inferenceWired': false,
          'ttsWired': false,
        };
      }
      if (call.method == 'speakTtsChunk') {
        speakCalled++;
        return {'ok': true};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(mlx, null));

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final controller = container.read(readAloudProvider.notifier);
    await controller.toggle('m4', '宝宝今天乖乖睡午觉了。');
    expect(speakCalled, 0);
    // Falls through to speechOutFor(...) instead of hitting the unwired MLX stub.
    controller.stop();
    expect(container.read(readAloudProvider).phase, ReadAloudPhase.idle);
  });
}
