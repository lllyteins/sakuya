import 'dart:convert';
import 'dart:typed_data';

enum FamilyMediaKind { image, audio }

/// Temporary single-turn multimodal attachment for local Gemma 4 E2B (Issue #11 R5 §7).
/// Never persisted as raw media, synced to NAS, sent to cloud delegation, logged, or reused in next-turn KV.
class FamilyMediaAttachment {
  const FamilyMediaAttachment._({
    required this.kind,
    required this.mediaType,
    required this.bytes,
    required this.label,
  });

  static const int maxRawBytes = 3 * 1024 * 1024; // 3 MiB
  static const int maxRequestBytes = 4 * 1024 * 1024; // 4 MiB
  static const int maxAudioSeconds = 15;
  static const int expectedSampleRate = 16000;

  final FamilyMediaKind kind;
  final String mediaType;
  final Uint8List bytes;
  final String label;

  /// Safe text placeholder for local persistence (never raw base64/binary).
  String get persistencePlaceholder => kind == FamilyMediaKind.image ? '[图片附件]' : '[语音附件]';

  /// Validates JPEG magic bytes (`FF D8 FF`) and <= 3 MiB raw size.
  static FamilyMediaAttachment fromJpegBytes(Uint8List bytes, {String label = '图片'}) {
    if (bytes.length < 4 || bytes.length > maxRawBytes) {
      throw const FormatException('image_size_invalid');
    }
    if (bytes[0] != 0xFF || bytes[1] != 0xD8 || bytes[2] != 0xFF) {
      throw const FormatException('image_signature_invalid');
    }
    return FamilyMediaAttachment._(
      kind: FamilyMediaKind.image,
      mediaType: 'image/jpeg',
      bytes: bytes,
      label: label,
    );
  }

  /// Validates standard 44-byte RIFF/WAVE PCM16 16kHz mono WAV header, data alignment,
  /// <= 15s duration, and <= 3 MiB raw size.
  static FamilyMediaAttachment fromPcm16WavBytes(Uint8List bytes, {String label = '语音'}) {
    if (bytes.length < 44 || bytes.length > maxRawBytes) {
      throw const FormatException('audio_size_invalid');
    }
    final bd = ByteData.sublistView(bytes);
    final riff = String.fromCharCodes(bytes.sublist(0, 4));
    final wave = String.fromCharCodes(bytes.sublist(8, 12));
    final fmt = String.fromCharCodes(bytes.sublist(12, 16));
    final dataTag = String.fromCharCodes(bytes.sublist(36, 40));
    if (riff != 'RIFF' || wave != 'WAVE' || fmt != 'fmt ' || dataTag != 'data') {
      throw const FormatException('wav_header_invalid');
    }
    final fmtSize = bd.getUint32(16, Endian.little);
    final audioFormat = bd.getUint16(20, Endian.little);
    final channels = bd.getUint16(22, Endian.little);
    final sampleRate = bd.getUint32(24, Endian.little);
    final bitsPerSample = bd.getUint16(34, Endian.little);
    final dataSize = bd.getUint32(40, Endian.little);
    if (fmtSize != 16 || audioFormat != 1 || channels != 1 || sampleRate != expectedSampleRate || bitsPerSample != 16) {
      throw const FormatException('wav_format_invalid');
    }
    if (dataSize == 0 || dataSize % 2 != 0 || 44 + dataSize != bytes.length) {
      throw const FormatException('wav_data_alignment_invalid');
    }
    final maxDataBytes = expectedSampleRate * 2 * maxAudioSeconds;
    if (dataSize > maxDataBytes) {
      throw const FormatException('wav_duration_exceeded');
    }
    return FamilyMediaAttachment._(
      kind: FamilyMediaKind.audio,
      mediaType: 'audio/wav',
      bytes: bytes,
      label: label,
    );
  }

  /// Builds Anthropic Messages content blocks for the last user message:
  /// - Image: `[image, text]`
  /// - Audio: `[audio]` (or `[audio, text]` if text is non-empty; empty draft allows audio-only)
  List<Map<String, Object?>> toAnthropicBlocks(String text) {
    final trimmed = text.trim();
    final mediaBlock = <String, Object?>{
      'type': kind == FamilyMediaKind.image ? 'image' : 'audio',
      'source': {
        'type': 'base64',
        'media_type': mediaType,
        'data': base64Encode(bytes),
      },
    };
    if (kind == FamilyMediaKind.audio && trimmed.isEmpty) {
      return [mediaBlock];
    }
    return [
      mediaBlock,
      {'type': 'text', 'text': trimmed.isEmpty ? '请查看这张图片。' : trimmed},
    ];
  }
}
