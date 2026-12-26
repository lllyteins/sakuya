import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../family_kb/family_providers.dart';
import '../state/app_mode_state.dart';
import '../tavern/tavern_settings.dart';
import 'mlx_channel.dart';
import 'mlx_models.dart';
import 'mlx_providers.dart';

/// Single arbiter for the exclusive MLX brain slot. Preferences
/// (`familyPreferOnDeviceProvider`, `TavernSettings.preferLocalGemma`) are pure
/// persisted choices; only this arbiter decides which concrete slot is loaded
/// and serializes every `switchBrainSlot` call so startup and mode changes
/// cannot race or leave native/UI state out of sync.
///
/// Policy (spec §2.2): Tavern owns the slot with Gemma 4 E2B when preferred and
/// verified; other modes restore Qwen3.5-4B when preferred and verified. While
/// native inference is not wired (`MlxStatus.inferenceWired == false`) or the
/// model files are not verified, no weights are loaded and any managed slot is
/// released back to cloud fallback.
class MlxSlotArbiter extends Notifier<void> {
  Future<void> _tail = Future.value();

  static const _managedSlots = {'qwen35_4b', 'gemma4_e2b'};

  @override
  void build() {
    ref.listen(appModeLaunchedProvider, (_, _) => unawaited(reconcile()));
    ref.listen(currentAppModeProvider, (_, _) => unawaited(reconcile()));
    ref.listen(familyPreferOnDeviceProvider, (_, _) => unawaited(reconcile()));
    ref.listen(tavernSettingsProvider.select((s) => s.preferLocalGemma), (_, _) => unawaited(reconcile()));
    ref.listen(familyQwen35ModelReadyProvider, (_, _) => unawaited(reconcile()));
    ref.listen(familyGemma4ModelReadyProvider, (_, _) => unawaited(reconcile()));
    ref.listen(mlxStatusProvider, (_, _) => unawaited(reconcile()));
    scheduleMicrotask(() => unawaited(reconcile()));
  }

  /// Queues a reconcile pass; passes run in order and read fresh state.
  Future<void> reconcile() {
    final next = _tail.then((_) => _reconcile()).catchError((Object _) {});
    _tail = next;
    return next;
  }

  Future<void> _reconcile() async {
    if (!ref.mounted || !ref.read(appModeLaunchedProvider)) return;
    final mode = ref.read(currentAppModeProvider);
    final preferQwen = ref.read(familyPreferOnDeviceProvider);
    final preferGemma = ref.read(tavernSettingsProvider).preferLocalGemma;
    final qwenReady = ref.read(familyQwen35ModelReadyProvider);
    final gemmaReady = ref.read(familyGemma4ModelReadyProvider);
    final status = await MlxChannel.getStatus();
    if (!ref.mounted || status == null || status.loopbackPort <= 0) return;
    final active = status.activeBrainSlot;
    var desired = 'none';
    String? modelPath;
    if (status.inferenceWired) {
      final root = ref.read(familyStorageRootProvider);
      if (mode == AppMode.tavern) {
        if (preferGemma && gemmaReady && root != null) {
          desired = 'gemma4_e2b';
          modelPath = mlxModelDirectory(root, mlxGemma4E2bModelId).path;
        }
      } else if (preferQwen && qwenReady && root != null) {
        desired = 'qwen35_4b';
        modelPath = mlxModelDirectory(root, mlxQwen35ModelId).path;
      }
    }
    if (!_managedSlots.contains(active) && !_managedSlots.contains(desired)) return;
    if (active == desired) return;
    try {
      await MlxChannel.switchBrainSlot(slot: desired, modelPath: modelPath);
    } catch (_) {
      // Missing native MLX channel (tests/desktop): preferences still persist.
    }
    if (ref.mounted) ref.invalidate(mlxStatusProvider);
  }
}

final mlxSlotArbiterProvider = NotifierProvider<MlxSlotArbiter, void>(MlxSlotArbiter.new);
