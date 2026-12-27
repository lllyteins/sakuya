import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../family_kb/family_providers.dart';
import '../state/app_mode_state.dart';
import 'mlx_channel.dart';
import 'mlx_models.dart';
import 'mlx_providers.dart';

/// Single arbiter for the exclusive on-device Gemma 4 E2B brain slot (Issue #11 R5 §5).
/// Both Family Assistant and Tavern share the exact same `gemma4_e2b` weight instance;
/// switching between Assistant and Tavern never reloads if already loaded at the same path.
/// Manual reload provides immediate feedback, deduplicates concurrent calls, reuses verified
/// files, and never clears the DB or triggers re-download.
class MlxSlotArbiter extends Notifier<void> {
  Future<void> _tail = Future.value();
  Future<Map<String, dynamic>>? _manualReloadInFlight;
  final Map<String, String> _failedSlotPath = {};
  String? _loadedPath;

  static const _managedSlots = {mlxGemma4E2bSlot};

  @override
  void build() {
    ref.listen(appModeLaunchedProvider, (_, _) => unawaited(reconcile()));
    ref.listen(currentAppModeProvider, (_, _) => unawaited(reconcile()));
    ref.listen(familyGemma4ModelReadyProvider, (_, _) => unawaited(reconcile()));
    ref.listen(mlxStatusProvider, (_, _) => unawaited(reconcile()));
    scheduleMicrotask(() => unawaited(reconcile()));
  }

  /// Clears a recorded failure for [modelId] (called after re-download, repair, or foreground resume).
  void clearFailureForModel(String modelId) {
    if (modelId == mlxGemma4E2bModelId) _failedSlotPath.remove(mlxGemma4E2bSlot);
  }

  /// Called on foreground resume after normal background expiry so weights can be re-checked.
  Future<void> onForegroundResume() {
    _failedSlotPath.remove(mlxGemma4E2bSlot);
    return reconcile();
  }

  /// Manual reload from UI: deduplicated, passes `retry: true` to clear safeModeTripped,
  /// reuses already-verified on-disk weights without touching DB or re-downloading.
  Future<Map<String, dynamic>> reloadNow() {
    final existing = _manualReloadInFlight;
    if (existing != null) return existing;
    final future = _runManualReload().whenComplete(() {
      _manualReloadInFlight = null;
    });
    _manualReloadInFlight = future;
    return future;
  }

  Future<Map<String, dynamic>> _runManualReload() async {
    if (!ref.mounted) return const {'ok': false, 'code': 'disposed'};
    final root = ref.read(familyStorageRootProvider);
    final gemmaReady = ref.read(familyGemma4ModelReadyProvider);
    if (root == null || !gemmaReady) {
      return const {'ok': false, 'code': 'model_not_ready'};
    }
    final modelPath = mlxModelDirectory(root, mlxGemma4E2bModelId).path;
    _failedSlotPath.remove(mlxGemma4E2bSlot);
    try {
      final res = await MlxChannel.switchBrainSlot(
        slot: mlxGemma4E2bSlot,
        modelPath: modelPath,
        retry: true,
      );
      if (res['ok'] == true) {
        _loadedPath = modelPath;
        _failedSlotPath.remove(mlxGemma4E2bSlot);
      } else {
        _failedSlotPath[mlxGemma4E2bSlot] = modelPath;
      }
      if (ref.mounted) ref.invalidate(mlxStatusProvider);
      return res;
    } catch (e) {
      _failedSlotPath[mlxGemma4E2bSlot] = modelPath;
      return const {'ok': false, 'code': 'load_failed'};
    }
  }

  /// Queues a serial reconcile pass; each pass reads fresh native status.
  Future<void> reconcile() {
    final next = _tail.then((_) => _reconcile()).catchError((Object _) {});
    _tail = next;
    return next;
  }

  Future<void> _reconcile() async {
    if (!ref.mounted || !ref.read(appModeLaunchedProvider)) return;
    final gemmaReady = ref.read(familyGemma4ModelReadyProvider);
    final status = await MlxChannel.getStatus();
    if (!ref.mounted || status == null || status.loopbackPort <= 0) return;

    final active = status.activeBrainSlot;
    var desired = 'none';
    String? modelPath;
    if (status.inferenceWired && status.thermalLevel != 'critical') {
      final root = ref.read(familyStorageRootProvider);
      if (gemmaReady && root != null && status.safeModeTripped != mlxGemma4E2bSlot) {
        desired = mlxGemma4E2bSlot;
        modelPath = mlxModelDirectory(root, mlxGemma4E2bModelId).path;
      }
    }

    if (desired != 'none' && modelPath != null && _failedSlotPath[desired] == modelPath) {
      return;
    }
    if (!_managedSlots.contains(active) && !_managedSlots.contains(desired)) return;
    if (active == desired && (desired == 'none' || _loadedPath == modelPath)) return;

    try {
      final res = await MlxChannel.switchBrainSlot(slot: desired, modelPath: modelPath);
      if (res['ok'] != true) {
        if (desired != 'none' && modelPath != null) {
          _failedSlotPath[desired] = modelPath;
        }
        return;
      }
      _loadedPath = desired == 'none' ? null : modelPath;
      _failedSlotPath.remove(desired);
    } catch (_) {
      if (desired != 'none' && modelPath != null) {
        _failedSlotPath[desired] = modelPath;
      }
      return;
    }
    if (ref.mounted) ref.invalidate(mlxStatusProvider);
  }
}

final mlxSlotArbiterProvider = NotifierProvider<MlxSlotArbiter, void>(MlxSlotArbiter.new);
