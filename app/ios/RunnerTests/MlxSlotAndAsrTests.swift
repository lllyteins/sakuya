import XCTest
@testable import Runner

final class MlxSlotAndAsrTests: XCTestCase {
  func testExclusiveBrainSlotNeverStacksMemory() {
    let suite = UserDefaults(suiteName: "test.mlx.slot.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    mgr.testLoadHandler = { _, _ in true }

    let r1 = mgr.switchBrainSlot(to: .qwen35_4b, modelPath: "/models/qwen35-4b")
    XCTAssertTrue(r1.ok)
    XCTAssertEqual(mgr.activeSlot, .qwen35_4b)
    XCTAssertEqual(mgr.estimatedFootprintMb(), 2500)

    let r2 = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b")
    XCTAssertTrue(r2.ok)
    XCTAssertEqual(mgr.activeSlot, .gemma4_e2b)
    // Must not stack 2500 + 2600; previous slot was evicted first.
    XCTAssertEqual(mgr.estimatedFootprintMb(), 2600)
  }

  func testProductionLoaderRejectsMissingModelPath() {
    let suite = UserDefaults(suiteName: "test.mlx.missing.\(UUID().uuidString)")!
    let mgr = MlxSlotManager(defaults: suite)
    let res = mgr.switchBrainSlot(to: .qwen35_4b, modelPath: "/nonexistent/path/qwen35")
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

  func testLoadingGuardTripsSafeModeAfterCrash() {
    let suiteName = "test.mlx.guard.\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: suiteName)!
    // Simulate a previous launch that crashed mid-load while loading gemma4_e2b.
    suite.set(BrainSlot.gemma4_e2b.rawValue, forKey: MlxSlotManager.loadingGuardKey)
    suite.synchronize()

    let mgr = MlxSlotManager(defaults: suite)
    XCTAssertEqual(mgr.safeModeTripped, BrainSlot.gemma4_e2b.rawValue)
    let res = mgr.switchBrainSlot(to: .gemma4_e2b, modelPath: "/models/gemma4-e2b")
    XCTAssertFalse(res.ok)
  }

  func testTokenIdTrieHotwordBiasHitsImmediately() {
    let trie = TokenIdTrie()
    trie.insert(tokenIds: [101, 202, 303], boost: 2.0)

    let rootBias = trie.nextTokenBiases(for: [])
    XCTAssertEqual(rootBias[101], 2.0)

    let midBias = trie.nextTokenBiases(for: [999, 101, 202])
    XCTAssertEqual(midBias[303], 2.0)
  }

  func testRepetitionLoopCutoffAndFluxBackgroundPause() {
    let looped = ["a", "b", "c", "d", "e", "f", "a", "b", "c", "d", "e", "f", "a", "b", "c", "d", "e", "f"]
    XCTAssertTrue(MlxLoopbackServer.hasRepetitionLoop(looped))
    XCTAssertFalse(MlxLoopbackServer.hasRepetitionLoop(["a", "b", "c", "d", "e", "f"]))

    let ok = MlxFluxEngine.shared.generateImage(
      prompt: "baby nursery",
      refImagePaths: [],
      width: 512,
      height: 512,
      steps: 4,
      isForegroundActive: { true }
    )
    XCTAssertNotNil(ok)
    XCTAssertLessThan(ok!.peakMb, 3000)

    let paused = MlxFluxEngine.shared.generateImage(
      prompt: "baby nursery",
      refImagePaths: [],
      width: 512,
      height: 512,
      steps: 4,
      isForegroundActive: { false }
    )
    XCTAssertNil(paused)
  }
}
