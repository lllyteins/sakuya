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

  /// Husband (iPhone 16): full-featured assistant + Tavern (Gemma 4 E2B) + FLUX.2 klein.
  static const husbandStandard = FamilyDevicePreset(
    deviceId: 'dev_husband',
    displayName: 'Standard Full Mode',
    familySimpleMode: false,
    scopes: ['real:family', 'real:husband'],
    modelsToSync: [
      mlxQwen35ModelId,
      mlxGemma4E2bModelId,
      mlxQwen3AsrModelId,
      mlxKokoroTtsModelId,
      mlxQwen3TtsModelId,
      mlxFlux2KleinModelId,
    ],
  );

  /// Wife (iPhone 16 Pro): Simple parenting mode, skips Tavern Gemma 4 & FLUX.2.
  static const wifeSimple = FamilyDevicePreset(
    deviceId: 'dev_wife',
    displayName: 'Family Simple Mode',
    familySimpleMode: true,
    scopes: ['real:family', 'real:wife'],
    modelsToSync: [
      mlxQwen35ModelId,
      mlxQwen3AsrModelId,
      mlxKokoroTtsModelId,
      mlxQwen3TtsModelId,
    ],
  );
}
