import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Explicit, granular user permissions for cloud DeepSeek usage (Issue #11 Track D).
///
/// Simply storing a DeepSeek API key does NOT grant blanket permission to upload
/// everyday conversations, nightly raw events, thermal fallbacks, or Tavern
/// summaries. Each capability must be explicitly authorized (or triggered by the
/// user) and degrades cleanly when offline, unauthorized, or missing a key.
class FamilyCloudPermissions {
  const FamilyCloudPermissions({
    this.allowDelegate = false,
    this.allowWebLookup = false,
    this.allowThermalFallback = false,
    this.allowTavernAuxiliary = false,
    this.allowLocalDistill = false,
  });

  /// Allow delegating hard questions to DeepSeek (via tool call or explicit user tap).
  final bool allowDelegate;

  /// Allow real-time web lookup / URL read via DeepSeek when delegating.
  final bool allowWebLookup;

  /// Allow automatic cloud fallback when device thermal state reaches serious/critical.
  final bool allowThermalFallback;

  /// Allow offloading Tavern director/summary auxiliary turns to cloud deepseek-flash.
  final bool allowTavernAuxiliary;

  /// Allow nightly local KB distillation to use cloud DeepSeek when local MLX is unavailable.
  final bool allowLocalDistill;

  FamilyCloudPermissions copyWith({
    bool? allowDelegate,
    bool? allowWebLookup,
    bool? allowThermalFallback,
    bool? allowTavernAuxiliary,
    bool? allowLocalDistill,
  }) => FamilyCloudPermissions(
    allowDelegate: allowDelegate ?? this.allowDelegate,
    allowWebLookup: allowWebLookup ?? this.allowWebLookup,
    allowThermalFallback: allowThermalFallback ?? this.allowThermalFallback,
    allowTavernAuxiliary: allowTavernAuxiliary ?? this.allowTavernAuxiliary,
    allowLocalDistill: allowLocalDistill ?? this.allowLocalDistill,
  );
}

class FamilyCloudPermissionsController extends Notifier<FamilyCloudPermissions> {
  static const _delegateKey = 'family_cloud_allow_delegate';
  static const _webKey = 'family_cloud_allow_web';
  static const _thermalKey = 'family_cloud_allow_thermal_fallback';
  static const _tavernAuxKey = 'family_cloud_allow_tavern_aux';
  static const _distillKey = 'family_cloud_allow_local_distill';

  late Future<void> _loaded;
  Future<void> _writeQueue = Future<void>.value();
  int _mutationEpoch = 0;
  Future<void> get ready => _loaded;

  @override
  FamilyCloudPermissions build() {
    _mutationEpoch = 0;
    _loaded = _load();
    return const FamilyCloudPermissions();
  }

  Future<void> _load() async {
    final loadEpoch = _mutationEpoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted || _mutationEpoch != loadEpoch) return;
      state = FamilyCloudPermissions(
        allowDelegate: prefs.getBool(_delegateKey) ?? false,
        allowWebLookup: prefs.getBool(_webKey) ?? false,
        allowThermalFallback: prefs.getBool(_thermalKey) ?? false,
        allowTavernAuxiliary: prefs.getBool(_tavernAuxKey) ?? false,
        allowLocalDistill: prefs.getBool(_distillKey) ?? false,
      );
    } catch (_) {}
  }

  Future<void> update({
    bool? allowDelegate,
    bool? allowWebLookup,
    bool? allowThermalFallback,
    bool? allowTavernAuxiliary,
    bool? allowLocalDistill,
  }) {
    _mutationEpoch += 1;
    final next = state.copyWith(
      allowDelegate: allowDelegate,
      allowWebLookup: allowWebLookup,
      allowThermalFallback: allowThermalFallback,
      allowTavernAuxiliary: allowTavernAuxiliary,
      allowLocalDistill: allowLocalDistill,
    );
    state = next;
    _writeQueue = _writeQueue.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(_delegateKey, next.allowDelegate);
        await prefs.setBool(_webKey, next.allowWebLookup);
        await prefs.setBool(_thermalKey, next.allowThermalFallback);
        await prefs.setBool(_tavernAuxKey, next.allowTavernAuxiliary);
        await prefs.setBool(_distillKey, next.allowLocalDistill);
      } catch (_) {}
    });
    return _writeQueue;
  }
}

final familyCloudPermissionsProvider =
    NotifierProvider<FamilyCloudPermissionsController, FamilyCloudPermissions>(
  FamilyCloudPermissionsController.new,
);
