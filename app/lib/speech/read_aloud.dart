// 朗读: one reply read aloud at a time, from the button under it (主对话) or
// its menu (酒馆). Tapping the one being read stops it; starting another,
// sending a message, or leaving the conversation stops it too.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../companion/companion_voice.dart';
import '../companion/companion_voice_source.dart';
import '../mlx/mlx_channel.dart';
import 'deepseek_speech.dart';
import 'speech_audio.dart';
import 'speech_out.dart';
import 'speech_settings.dart';

/// Parsed `[emo:<tag> | style:<instruction>]` header stripped from displayed/spoken text.
class EmotionDirective {
  const EmotionDirective({
    required this.emotion,
    required this.cleanText,
    this.styleInstruction,
  });

  final String emotion;
  final String? styleInstruction;
  final String cleanText;
}

final _emotionHeaderRe = RegExp(r'^\s*\[emo:([a-zA-Z0-9_-]+)(?:\s*\|\s*style:([^\]]+))?\]\s*');

EmotionDirective parseEmotionDirective(String raw) {
  final m = _emotionHeaderRe.firstMatch(raw);
  if (m == null) {
    return EmotionDirective(emotion: 'neutral', cleanText: raw);
  }
  return EmotionDirective(
    emotion: m.group(1)!.trim(),
    styleInstruction: m.group(2)?.trim(),
    cleanText: raw.substring(m.end),
  );
}

/// Strips the hidden `[emo:<tag> | style:...]` directive before rendering chat bubbles.
String stripEmotionDirective(String raw) => parseEmotionDirective(raw).cleanText;

/// Active local `.voicepack` directory path for Qwen3-TTS (override in character/companion state).
final mlxVoicepackPathProvider = Provider<String?>((ref) => null);

/// Splits text for streaming TTS: first chunk emits at the first sentence boundary
/// once >= [firstChunkMinChars] (8 chars) for <100ms first audio, then 100-150 chars per chunk.
List<String> chunkForStreamingTts(
  String text, {
  int firstChunkMinChars = 8,
  int maxChunkChars = 140,
}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const [];
  final chunks = <String>[];
  final punct = RegExp(r'[，。！？…,.!?]');
  var start = 0;

  while (start < trimmed.length) {
    final remaining = trimmed.length - start;
    if (chunks.isEmpty && remaining > firstChunkMinChars) {
      final slice = trimmed.substring(start);
      final match = punct.allMatches(slice).where((m) => m.end >= firstChunkMinChars).firstOrNull;
      if (match != null && match.end <= maxChunkChars) {
        chunks.add(slice.substring(0, match.end).trim());
        start += match.end;
        continue;
      }
    }
    if (remaining <= maxChunkChars) {
      chunks.add(trimmed.substring(start).trim());
      break;
    }
    final window = trimmed.substring(start, start + maxChunkChars);
    final lastPunct = punct.allMatches(window).lastOrNull;
    final cut = (lastPunct != null && lastPunct.end >= 40) ? lastPunct.end : maxChunkChars;
    chunks.add(trimmed.substring(start, start + cut).trim());
    start += cut;
  }
  return chunks.where((c) => c.isNotEmpty).toList();
}

enum ReadAloudPhase { idle, loading, playing }

class ReadAloudState {
  const ReadAloudState({this.id, this.phase = ReadAloudPhase.idle});

  /// The reply being read (its message id), or null.
  final String? id;
  final ReadAloudPhase phase;

  ReadAloudPhase phaseOf(String messageId) => messageId == id ? phase : ReadAloudPhase.idle;
}

class ReadAloudController extends Notifier<ReadAloudState> {
  SpeechOut? _out;

  /// Goes up with every start and stop: a start that waited across one gives up.
  int _run = 0;
  StreamSubscription<SpeechOutEvent>? _sub;
  StreamSubscription<Map<String, dynamic>>? _mlxSub;
  Completer<void>? _mlxDone;

  @override
  ReadAloudState build() {
    ref.onDispose(() {
      _out?.stop();
      unawaited(_sub?.cancel());
      unawaited(_mlxSub?.cancel());
      final done = _mlxDone;
      if (done != null && !done.isCompleted) done.complete();
      _mlxDone = null;
    });
    return const ReadAloudState();
  }

  /// Reads [markdown] (the reply [messageId]) aloud, or stops it when it is
  /// the one being read. [onError] hears why it could not.
  Future<void> toggle(String messageId, String markdown, {void Function(Object error)? onError}) async {
    final reading = state.id;
    stop();
    if (reading == messageId) return;
    // Strip hidden [emo:...|style:...] directive before markdown cleanup.
    final directive = parseEmotionDirective(markdown);
    // Keys and tokens were masked by the caller (readAloudReply).
    final text = speakable(directive.cleanText);
    if (text.isEmpty) {
      onError?.call(const DeepSeekSpeechError(DeepSeekSpeechFailure.rejected));
      return;
    }
    state = ReadAloudState(id: messageId, phase: ReadAloudPhase.loading);
    final run = ++_run;
    final mlx = await MlxChannel.getStatus();
    if (run != _run || !ref.mounted) return;
    // Gate on mlx.ttsWired (mirrors inferenceWired) so iOS falls through to configured
    // speechOutFor(...) instead of hitting an unwired .voicepack stub.
    if (mlx != null && mlx.ttsWired && mlx.loopbackPort > 0 && mlx.safeModeTripped != 'qwen3_tts') {
      final preferSystem = mlx.thermalLevel == 'serious' || mlx.thermalLevel == 'critical';
      final voicepackPath = ref.read(mlxVoicepackPathProvider);
      final chunks = chunkForStreamingTts(text);
      if (chunks.isEmpty) {
        state = const ReadAloudState();
        return;
      }
      var enqueueFinished = false;
      String? lastAcceptedUtteranceId;
      final completedUtteranceIds = <String>{};
      final done = Completer<void>();
      final sub = MlxChannel.events.listen((event) {
        if (event['type'] != 'tts_progress') return;
        final phase = event['state'];
        if (phase == 'interrupted_route_change') {
          // Any chunk interrupted by headphone disconnect stops the whole reply immediately.
          if (!done.isCompleted) done.complete();
          return;
        }
        if (phase != 'done') return;
        final utteranceId = event['utteranceId'] as String?;
        if (utteranceId != null) {
          completedUtteranceIds.add(utteranceId);
          if (!enqueueFinished || utteranceId != lastAcceptedUtteranceId) return;
        } else if (!enqueueFinished) {
          return;
        }
        if (!done.isCompleted) done.complete();
      }, onError: (Object _) {});
      _mlxDone = done;
      _mlxSub = sub;
      state = ReadAloudState(id: messageId, phase: ReadAloudPhase.playing);
      try {
        for (var i = 0; i < chunks.length; i++) {
          if (run != _run || !ref.mounted || done.isCompleted) {
            _clearMlx(sub, done);
            if (run == _run && ref.mounted) state = const ReadAloudState();
            return;
          }
          final uid = '${messageId}_$i';
          final accepted = await MlxChannel.speakTtsChunk(
            utteranceId: uid,
            text: chunks[i],
            voicepackPath: voicepackPath,
            emotion: directive.emotion,
            styleInstruction: directive.styleInstruction,
            preferSystemFallback: preferSystem,
          );
          if (accepted) lastAcceptedUtteranceId = uid;
        }
        enqueueFinished = true;
      } catch (error) {
        if (lastAcceptedUtteranceId != null) {
          unawaited(MlxChannel.stopTts());
        }
        if (run == _run && ref.mounted) {
          _clearMlx(sub, done);
          state = const ReadAloudState();
          onError?.call(error);
        }
        return;
      }
      if (run != _run || !ref.mounted) {
        _clearMlx(sub, done);
        return;
      }
      // Only wait if at least one chunk was accepted and its `done` hasn't already arrived.
      if (lastAcceptedUtteranceId != null &&
          !done.isCompleted &&
          !completedUtteranceIds.contains(lastAcceptedUtteranceId)) {
        await done.future;
      }
      if (run != _run || !ref.mounted) {
        _clearMlx(sub, done);
        return;
      }
      _clearMlx(sub, done);
      state = const ReadAloudState();
      return;
    }
    // The chosen voice, once the settings have been read (never a guess).
    final settings = await ref.read(speechVoiceSettingsProvider.notifier).ready();
    if (run != _run || !ref.mounted) return;
    final speaker = ref.read(speechSpeakerProvider);
    if (settings.source != CompanionVoiceSource.deepseek && !await speaker.ready(settings)) {
      if (run != _run || !ref.mounted) return;
      state = const ReadAloudState();
      onError?.call(const ReadAloudNotSetUp());
      return;
    }
    if (run != _run || !ref.mounted) return;
    final out = speechOutFor(
      settings,
      deepseek: ref.read(deepSeekSpeechProvider),
      audio: ref.read(speechAudioProvider),
      speaker: speaker,
      gap: ref.read(deepSeekSpeechGapProvider),
    );
    _out = out;
    _sub = out.events.listen((event) {
      if (!identical(_out, out)) return;
      switch (event) {
        case SpeechOutStarted():
          state = ReadAloudState(id: messageId, phase: ReadAloudPhase.playing);
        case SpeechOutDone():
          _clear(out);
        case SpeechOutFailed(:final error):
          _clear(out);
          onError?.call(error);
        case SpeechOutLevel():
          break;
      }
    });
    out
      ..add(text)
      ..finish();
  }

  void _clear(SpeechOut out) {
    if (!identical(_out, out)) return;
    _out = null;
    unawaited(_sub?.cancel());
    _sub = null;
    state = const ReadAloudState();
  }

  void _clearMlx(StreamSubscription<Map<String, dynamic>> sub, Completer<void> done) {
    unawaited(sub.cancel());
    if (identical(_mlxSub, sub)) _mlxSub = null;
    if (identical(_mlxDone, done)) _mlxDone = null;
  }

  /// Stops reading when what is being read is one [reading] owns (a page closing).
  void stopWhere(bool Function(String id) reading) {
    // Called just after a page closes, by when the whole app may have gone.
    if (!ref.mounted) return;
    final id = state.id;
    if (id != null && reading(id)) stop();
  }

  /// Silence: nothing is read any more.
  void stop() {
    _run++;
    final out = _out;
    _out = null;
    unawaited(_sub?.cancel());
    _sub = null;
    final mlxSub = _mlxSub;
    _mlxSub = null;
    unawaited(mlxSub?.cancel());
    final done = _mlxDone;
    _mlxDone = null;
    if (done != null && !done.isCompleted) done.complete();
    out?.stop();
    unawaited(MlxChannel.stopTts());
    if (state.id != null) state = const ReadAloudState();
  }
}

/// The chosen voice isn't filled in (a key, an address).
class ReadAloudNotSetUp implements Exception {
  const ReadAloudNotSetUp();
}

final readAloudProvider = NotifierProvider<ReadAloudController, ReadAloudState>(ReadAloudController.new);
