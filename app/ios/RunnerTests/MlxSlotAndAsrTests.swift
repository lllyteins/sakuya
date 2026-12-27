import XCTest
@testable import Runner

final class MlxSlotAndAsrTests: XCTestCase {
  func testExclusiveGemmaSlotAndSingleLease() {
    let suite = UserDefaults(suiteName: "test.mlx.slot.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    mgr.testLoadHandler = { _, _ in true }
    mgr.testAvailableMemoryMiB = { 4096 }

    // Legacy Qwen slot is rejected on phone.
    let qwen = mgr.switchBrainSlot(to: .qwen35_4b, modelPath: "/models/qwen35-4b")
    XCTAssertFalse(qwen.ok)
    XCTAssertEqual(qwen.code, "unsupported_slot")

    let r1 = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b")
    XCTAssertTrue(r1.ok)
    XCTAssertEqual(mgr.activeSlot, .gemma4_e2b)
    XCTAssertEqual(mgr.estimatedFootprintMb(), 2500)

    // First lease succeeds; second concurrent lease is rejected with busy.
    guard case .success(let lease1) = mgr.acquireGenerationLease(expectedModel: "gemma4_e2b") else {
      XCTFail("Expected first lease to succeed")
      return
    }
    if case .failure(let err) = mgr.acquireGenerationLease(expectedModel: "gemma4_e2b") {
      XCTAssertEqual(err.controlledCode, "model_busy")
    } else {
      XCTFail("Expected second lease to fail with model_busy")
    }
    mgr.releaseGenerationLease(lease1)
  }

  func testProductionLoaderRejectsMissingModelPath() {
    let suite = UserDefaults(suiteName: "test.mlx.missing.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    let res = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/nonexistent/path/gemma4")
    XCTAssertFalse(res.ok)
    XCTAssertEqual(mgr.activeSlot, .none)
  }

  func testWillResignActiveHaltsGpuBeforeBackground() {
    let suite = UserDefaults(suiteName: "test.mlx.resign.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    XCTAssertTrue(mgr.isGpuExecutionAllowed)
    mgr.handleWillResignActive()
    XCTAssertFalse(mgr.isGpuExecutionAllowed)
    mgr.handleDidBecomeActive()
    XCTAssertTrue(mgr.isGpuExecutionAllowed)
  }

  func testLoopbackServerStartsWithoutDeadlock() {
    let res = MlxLoopbackServer.shared.startIfNeeded()
    XCTAssertGreaterThan(res.port, 0)
    XCTAssertFalse(res.token.isEmpty)
  }

  func testLoadingGuardTripsSafeModeAndRecoversOnExplicitRetry() {
    let suiteName = "test.mlx.guard.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: suiteName)!
    suite.set(BrainSlot.gemma4_e2b.rawValue, forKey: MlxSlotManager.loadingGuardKey)
    suite.synchronize()

    let mgr = MlxSlotManager(defaults: suite)
    mgr.testLoadHandler = { _, _ in true }
    XCTAssertEqual(mgr.safeModeTripped, BrainSlot.gemma4_e2b.rawValue)

    // Auto load blocked while safeModeTripped.
    let blocked = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b", retry: false)
    XCTAssertFalse(blocked.ok)
    XCTAssertEqual(blocked.code, "safe_mode_tripped")

    // Explicit manual retry recovers.
    let recovered = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b", retry: true)
    XCTAssertTrue(recovered.ok)
    XCTAssertNil(mgr.safeModeTripped)
  }

  func testMemoryWarningBoundaryKeepsOrEvictsWeights() {
    let suite = UserDefaults(suiteName: "test.mlx.mem.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    mgr.testLoadHandler = { _, _ in true }
    var avail = 1024
    mgr.testAvailableMemoryMiB = { avail }

    XCTAssertTrue(mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b").ok)
    // First warning with plenty of headroom (>= 448 MiB) keeps weights loaded.
    mgr.handleMemoryWarning()
    XCTAssertEqual(mgr.activeSlot, .gemma4_e2b)

    // Low available memory (< 512 MiB on repeated warning within 30s) evicts weights.
    avail = 400
    mgr.handleMemoryWarning()
    XCTAssertEqual(mgr.activeSlot, .none)
  }

  func testTokenIdTrieHotwordBiasHitsImmediately() {
    let trie = TokenIdTrie()
    trie.insert(tokenIds: [101, 202, 303], boost: 2.0)

    let rootBias = trie.nextTokenBiases(for: [])
    XCTAssertEqual(rootBias[101], 2.0)

    let midBias = trie.nextTokenBiases(for: [999, 101, 202])
    XCTAssertEqual(midBias[303], 2.0)
  }

  func testRepetitionLoopAndUnwiredFluxDoesNotEvictGemma() {
    let looped = ["a", "b", "c", "d", "e", "f", "a", "b", "c", "d", "e", "f", "a", "b", "c", "d", "e", "f"]
    XCTAssertTrue(MlxLoopbackServer.hasRepetitionLoop(looped))
    XCTAssertFalse(MlxLoopbackServer.hasRepetitionLoop(["a", "b", "c", "d", "e", "f"]))

    let res = MlxFluxEngine.shared.generateImage(
      prompt: "baby nursery",
      refImagePaths: [],
      width: 512,
      height: 512,
      steps: 4,
      isForegroundActive: { true }
    )
    XCTAssertNil(res)
  }
}
