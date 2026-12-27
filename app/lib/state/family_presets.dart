import '../mlx/mlx_models.dart';

/// Dual-device FamilyPocket configuration presets (spec section 1.1 & v3.0 Standalone-First).
class FamilyDevicePreset {
  const FamilyDevicePreset({
    required this.deviceId,
    required this.displayName,
    required this.familySimpleMode,
    required this.scopes,
    required this.modelsToSync,
  });

  final String deviceId;
  final String displayName;
  final bool familySimpleMode;
  final List<String> scopes;
  final List<String> modelsToSync;

  /// Empty-permissions placeholder used while persisted device identity is
  /// loading or failed to load. Must never grant read/write/sync scopes.
  static const unconfirmed = FamilyDevicePreset(
    deviceId: '',
    displayName: '未确认成员',
    familySimpleMode: true,
    scopes: [],
    modelsToSync: [],
  );

  /// Husband (iPhone 16): full-featured assistant + Tavern (single Gemma 4 E2B).
  static const husbandStandard = FamilyDevicePreset(
    deviceId: 'dev_husband',
    displayName: 'Standard Full Mode',
    familySimpleMode: false,
    scopes: ['real:family', 'real:husband'],
    modelsToSync: [
      mlxGemma4E2bModelId,
    ],
  );

  /// Wife (iPhone 16 Pro): Family Simple Mode (assistant only, single Gemma 4 E2B).
  static const wifeSimple = FamilyDevicePreset(
    deviceId: 'dev_wife',
    displayName: 'Family Simple Mode',
    familySimpleMode: true,
    scopes: ['real:family', 'real:wife'],
    modelsToSync: [
      mlxGemma4E2bModelId,
    ],
  );

  static FamilyDevicePreset? fromDeviceId(Object? raw) {
    if (raw is! String) return null;
    if (raw == husbandStandard.deviceId) return husbandStandard;
    if (raw == wifeSimple.deviceId) return wifeSimple;
    return null;
  }
}
