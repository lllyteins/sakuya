import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../companion/family_media.dart';
import '../common/app_sheet.dart';
import '../theme/app_icons.dart';

/// Bottom sheet for attaching a single temporary photo (<=768px JPEG) or
/// short voice clip (<=15s 16kHz mono PCM16 WAV) for on-device Gemma 4 E2B.
/// Selecting or recording never auto-sends.
class FamilyMediaSheet extends StatelessWidget {
  const FamilyMediaSheet({
    super.key,
    required this.onPickImage,
    required this.onRecordAudio,
  });

  final Future<FamilyMediaAttachment?> Function() onPickImage;
  final Future<FamilyMediaAttachment?> Function() onRecordAudio;

  static Future<FamilyMediaAttachment?> show(
    BuildContext context, {
    required Future<FamilyMediaAttachment?> Function() onPickImage,
    required Future<FamilyMediaAttachment?> Function() onRecordAudio,
  }) {
    return showAppSheet<FamilyMediaAttachment>(
      context,
      builder: (_) => FamilyMediaSheet(
        onPickImage: onPickImage,
        onRecordAudio: onRecordAudio,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetHeader('添加本机多模态附件'),
            const SizedBox(height: 8),
            Text(
              '每次限一份临时附件，仅用于本机 Gemma 4 E2B 推理，不上传云端、不写入同步流。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            ListTile(
              key: const ValueKey('family-media-pick-image'),
              leading: const Icon(Icons.photo_outlined),
              title: const Text('选择照片'),
              subtitle: const Text('自动压缩至最长边 768px JPEG（≤3 MiB），选完不自动发送'),
              onTap: () async {
                final picked = await onPickImage();
                if (context.mounted) Navigator.of(context).pop(picked);
              },
            ),
            ListTile(
              key: const ValueKey('family-media-record-audio'),
              leading: const Icon(Icons.mic_none_outlined),
              title: const Text('录制语音（最长 15 秒）'),
              subtitle: const Text('16 kHz 单声道 WAV 直接交给本机模型理解，支持空草稿发送'),
              onTap: () async {
                final clip = await onRecordAudio();
                if (context.mounted) Navigator.of(context).pop(clip);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Builds a valid minimal 44-byte 16kHz mono PCM16 WAV buffer from raw PCM samples.
Uint8List encodePcm16Mono16kWav(Uint8List pcmBytes) {
  final out = ByteData(44 + pcmBytes.length);
  void writeAscii(int offset, String s) {
    for (var i = 0; i < s.length; i++) {
      out.setUint8(offset + i, s.codeUnitAt(i));
    }
  }
  writeAscii(0, 'RIFF');
  out.setUint32(4, 36 + pcmBytes.length, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  out.setUint32(16, 16, Endian.little);
  out.setUint16(20, 1, Endian.little);
  out.setUint16(22, 1, Endian.little);
  out.setUint32(24, 16000, Endian.little);
  out.setUint32(28, 16000 * 2, Endian.little);
  out.setUint16(32, 2, Endian.little);
  out.setUint16(34, 16, Endian.little);
  writeAscii(36, 'data');
  out.setUint32(40, pcmBytes.length, Endian.little);
  final bytes = out.buffer.asUint8List();
  bytes.setRange(44, 44 + pcmBytes.length, pcmBytes);
  return bytes;
}
