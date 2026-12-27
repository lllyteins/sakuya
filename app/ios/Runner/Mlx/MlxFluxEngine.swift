import Foundation

/// FLUX.2 [klein] renderer is not linked in this build (Issue #11 R5 §0.4 & §5).
/// Reports unavailable honestly without generating placeholder files or evicting Gemma 4 E2B.
final class MlxFluxEngine {
  static let shared = MlxFluxEngine()

  static let imageGenerationWired = false

  var onStepProgress: ((Int, Int) -> Void)?

  func generateImage(
    prompt: String,
    refImagePaths: [String],
    width: Int,
    height: Int,
    steps: Int,
    isForegroundActive: () -> Bool = { true }
  ) -> (imagePath: String, sha256: String, elapsedMs: Int, peakMb: Int)? {
    return nil
  }
}
