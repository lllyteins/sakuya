import 'dart:async';

import 'package:flutter/services.dart';

/// Immutable snapshot returned by `dsh/mlx` `getStatus`.
class MlxStatus {
  const MlxStatus({
    required this.loopbackPort,
    required this.loopbackToken,
    required this.activeBrainSlot,
    required this.asrLoaded,
    required this.ttsLoaded,
    required this.memoryFootprintMb,
    required this.thermalLevel,
    this.safeModeTripped,
    this.inferenceWired = false,
    this.ttsWired = false,
  });

  final int loopbackPort;
  final String loopbackToken;
  final String activeBrainSlot;
  final bool asrLoaded;
  final bool ttsLoaded;
  final int memoryFootprintMb;
  final String thermalLevel;
  final String? safeModeTripped;

  /// Whether the native loopback server can actually generate replies. False
  /// until Phase Next wires MLXLLM/MLXVLM; callers must keep cloud fallback.
  final bool inferenceWired;

  /// Whether native MLXAudioTTS synthesis is wired. False until Phase Next so
  /// ReadAloudController falls through to configured `speechOutFor(...)`.
  final bool ttsWired;

  String get loopbackBaseUrl => 'http://127.0.0.1:$loopbackPort';

  factory MlxStatus.fromMap(Map<Object?, Object?> map) {
    return MlxStatus(
      loopbackPort: (map['loopbackPort'] as num?)?.toInt() ?? 0,
      loopbackToken: (map['loopbackToken'] as String?) ?? '',
      activeBrainSlot: (map['activeBrainSlot'] as String?) ?? 'none',
      asrLoaded: (map['asrLoaded'] as bool?) ?? false,
      ttsLoaded: (map['ttsLoaded'] as bool?) ?? false,
      memoryFootprintMb: (map['memoryFootprintMb'] as num?)?.toInt() ?? 0,
      thermalLevel: (map['thermalLevel'] as String?) ?? 'unknown',
      safeModeTripped: map['safeModeTripped'] as String?,
      inferenceWired: (map['inferenceWired'] as bool?) ?? false,
      ttsWired: (map['ttsWired'] as bool?) ?? false,
    );
  }
}

/// Dart client for the iOS native `dsh/mlx` MethodChannel and `dsh/mlx/events` EventChannel.
class MlxChannel {
  static const MethodChannel _methods = MethodChannel('dsh/mlx');
  static const EventChannel _events = EventChannel('dsh/mlx/events');

  static Stream<Map<String, dynamic>>? _eventStream;

  static Stream<Map<String, dynamic>> get events {
    _eventStream ??= _events.receiveBroadcastStream().map((dynamic raw) {
      if (raw is Map) {
        return raw.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{};
    });
    return _eventStream!;
  }

  static Future<MlxStatus?> getStatus() async {
    try {
      final raw = await _methods.invokeMapMethod<Object?, Object?>('getStatus');
      return raw == null ? null : MlxStatus.fromMap(raw);
    } on MissingPluginException {
      return null;
    }
  }

  static Future<Map<String, dynamic>> switchBrainSlot({
    required String slot,
    String? modelPath,
    bool retry = false,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'switchBrainSlot',
      <String, Object?>{'slot': slot, 'modelPath': ?modelPath, 'retry': retry},
    );
    return _toStringMap(raw);
  }

  static Future<String> startQuickVoiceCapture({
    List<String> hotwords = const [],
    String contextPrompt = '',
    bool silentFeedback = false,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'startQuickVoiceCapture',
      <String, Object?>{
        'hotwords': hotwords,
        'contextPrompt': contextPrompt,
        'silentFeedback': silentFeedback,
      },
    );
    return (raw?['captureId'] as String?) ?? '';
  }

  static Future<Map<String, dynamic>> stopQuickVoiceCapture({
    required String captureId,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'stopQuickVoiceCapture',
      <String, Object?>{'captureId': captureId},
    );
    return _toStringMap(raw);
  }

  static Future<bool> speakTtsChunk({
    required String utteranceId,
    required String text,
    String? voicepackPath,
    String emotion = 'neutral',
    String? styleInstruction,
    bool preferSystemFallback = false,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'speakTtsChunk',
      <String, Object?>{
        'utteranceId': utteranceId,
        'text': text,
        'voicepackPath': ?voicepackPath,
        'emotion': emotion,
        'styleInstruction': ?styleInstruction,
        'preferSystemFallback': preferSystemFallback,
      },
    );
    return (raw?['ok'] as bool?) ?? false;
  }

  static Future<void> stopTts() async {
    try {
      await _methods.invokeMethod<void>('stopTts');
    } on MissingPluginException {
      // Non-iOS platforms do not expose dsh/mlx.
    }
  }

  static Future<bool> encodeCustomVoicepack({
    required String rawPcmPath,
    required String emotionTag,
    required String outputVoicepackPath,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'encodeCustomVoicepack',
      <String, Object?>{
        'rawPcmPath': rawPcmPath,
        'emotionTag': emotionTag,
        'outputVoicepackPath': outputVoicepackPath,
      },
    );
    return (raw?['ok'] as bool?) ?? false;
  }

  static Future<Map<String, dynamic>> generateImage({
    required String prompt,
    List<String> refImagePaths = const [],
    int width = 512,
    int height = 512,
    int steps = 4,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'generateImage',
      <String, Object?>{
        'prompt': prompt,
        'refImagePaths': refImagePaths,
        'width': width,
        'height': height,
        'steps': steps,
      },
    );
    return _toStringMap(raw);
  }

  static Future<Map<String, dynamic>> embedAndDetectFaces({
    List<String>? texts,
    String? imagePath,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'embedAndDetectFaces',
      <String, Object?>{
        'texts': ?texts,
        'imagePath': ?imagePath,
      },
    );
    return _toStringMap(raw);
  }

  static Future<Map<String, dynamic>> runNativeTool({
    required String tool,
    required String title,
    int? fireAtMs,
    int? startAtMs,
    int? endAtMs,
    String? input,
  }) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>(
      'runNativeTool',
      <String, Object?>{
        'tool': tool,
        'title': title,
        'fireAtMs': ?fireAtMs,
        'startAtMs': ?startAtMs,
        'endAtMs': ?endAtMs,
        'input': ?input,
      },
    );
    return _toStringMap(raw);
  }

  static Map<String, dynamic> _toStringMap(Map<Object?, Object?>? raw) {
    if (raw == null) return const {};
    return raw.map((k, v) => MapEntry(k.toString(), v));
  }
}
