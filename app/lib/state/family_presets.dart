/// Dual-device FamilyPocket configuration presets (spec section 1.1 & Phase 5).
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
      'mlx-community/Qwen3.5-4B-4bit',
      'mlx-community/gemma-4-e2b-it-4bit',
      'mlx-community/Qwen3-ASR-0.6B-4bit',
      'mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit',
      'flux2-klein-4b-pruned-4bit',
    ],
  );

  /// Wife (iPhone 16 Pro): Simple parenting mode (~3.4 GB), skips Tavern Gemma 4 & FLUX.2.
  static const wifeSimple = FamilyDevicePreset(
    deviceId: 'dev_wife',
    displayName: 'Family Simple Mode',
    familySimpleMode: true,
    scopes: ['real:family', 'real:wife'],
    modelsToSync: [
      'mlx-community/Qwen3.5-4B-4bit',
      'mlx-community/Qwen3-ASR-0.6B-4bit',
      'mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit',
    ],
  );
}
