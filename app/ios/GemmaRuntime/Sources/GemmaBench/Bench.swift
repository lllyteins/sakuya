import Darwin
import Foundation
import GemmaRuntime

#if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

// MARK: - Memory Sampler (25 ms phys_footprint)

final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var peakBytes: UInt64 = 0
    private let queue = DispatchQueue(label: "app.familypocket.gemma.bench.mem")

    func start() {
        sampleOnce()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
        t.setEventHandler { [weak self] in
            self?.sampleOnce()
        }
        lock.lock()
        timer = t
        lock.unlock()
        t.resume()
    }

    func stop() {
        lock.lock()
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
        sampleOnce()
    }

    func resetPeak() {
        let now = Self.currentFootprintBytes()
        lock.lock()
        peakBytes = now
        lock.unlock()
    }

    var peakMiB: Int {
        lock.lock()
        defer { lock.unlock() }
        return Int(peakBytes / (1024 * 1024))
    }

    var currentMiB: Int {
        Int(Self.currentFootprintBytes() / (1024 * 1024))
    }

    private func sampleOnce() {
        let bytes = Self.currentFootprintBytes()
        lock.lock()
        if bytes > peakBytes {
            peakBytes = bytes
        }
        lock.unlock()
    }

    static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

// MARK: - Helpers

struct BenchOptions {
    var modelPath: String = ""
    var window: Int = 32_000
    var useCPU: Bool = false
    var runKV: Bool = false
    var runLimits: Bool = false
    var runCancel: Bool = false
    var runImage: Bool = false
    var audioPath: String? = nil
    var runTools: Bool = false
    var runLong: Bool = false
    var runSwitch: Bool = false
    var runHistory: Bool = false
    var runReload: Bool = false
}

func parseArgs(_ args: [String]) throws -> BenchOptions {
    guard args.count >= 3 else {
        throw GemmaError.invalidArgument(
            "Usage: GemmaBench <model_path> <window> [--cpu] [--kv] [--limits] [--cancel] [--image] [--audio <wav>] [--tools] [--long] [--switch] [--history] [--reload]"
        )
    }
    var opts = BenchOptions()
    opts.modelPath = args[1]
    guard let w = Int(args[2]) else {
        throw GemmaError.invalidArgument("Invalid window: \(args[2])")
    }
    opts.window = w

    var i = 3
    while i < args.count {
        switch args[i] {
        case "--cpu": opts.useCPU = true
        case "--kv": opts.runKV = true
        case "--limits": opts.runLimits = true
        case "--cancel": opts.runCancel = true
        case "--image": opts.runImage = true
        case "--audio":
            guard i + 1 < args.count else {
                throw GemmaError.invalidArgument("--audio requires a WAV path")
            }
            i += 1
            opts.audioPath = args[i]
        case "--tools": opts.runTools = true
        case "--long": opts.runLong = true
        case "--switch": opts.runSwitch = true
        case "--history": opts.runHistory = true
        case "--reload": opts.runReload = true
        default:
            throw GemmaError.invalidArgument("Unknown flag: \(args[i])")
        }
        i += 1
    }
    return opts
}

func randomCode(_ length: Int = 6) -> String {
    let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    return String((0..<length).map { _ in chars.randomElement()! })
}

func fillerText(approxTokens: Int) -> String {
    guard approxTokens > 0 else { return "" }
    // Each sentence is roughly ~10 tokens.
    let unit = "The quick brown fox jumps over the lazy dog near the quiet river. "
    let repeats = max(1, approxTokens / 14)
    return String(repeating: unit, count: repeats)
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

func timedGenerate(
    engine: GemmaEngine,
    label: String,
    messages: [GemmaMessage],
    tools: [GemmaTool] = [],
    maxTokens: Int = 64,
    temperature: Double = 0.0,
    sessionID: String? = nil,
    shouldContinue: (@Sendable () -> Bool)? = nil,
    sampler: FootprintSampler
) throws -> (reply: GemmaReply, firstMs: Int, totalMs: Int) {
    let start = DispatchTime.now().uptimeNanoseconds
    let firstNsBox = LockedBox<UInt64?>(nil)

    let reply = try engine.generate(
        messages: messages,
        tools: tools,
        maxTokens: maxTokens,
        temperature: temperature,
        sessionID: sessionID,
        shouldContinue: shouldContinue,
        onChunk: { chunk in
            guard !chunk.isEmpty else { return }
            firstNsBox.withLock { val in
                if val == nil {
                    val = DispatchTime.now().uptimeNanoseconds
                }
            }
        }
    )
    let end = DispatchTime.now().uptimeNanoseconds
    let fNs = firstNsBox.withLock { $0 } ?? end

    let firstMs = Int((fNs - start) / 1_000_000)
    let totalMs = Int((end - start) / 1_000_000)

    print(
        "[\(label)] firstMs=\(firstMs) totalMs=\(totalMs) stop=\(reply.finishReason.rawValue) " +
        "window=\(reply.window) cached=\(reply.cachedTokens) prefilled=\(reply.prefilledTokens) " +
        "generated=\(reply.outputTokens) peakMiB=\(sampler.peakMiB)"
    )
    return (reply, firstMs, totalMs)
}

func makeSyntheticRedJPEG() -> Data? {
    #if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
    let width = 64
    let height = 64
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
        data as CFMutableData,
        UTType.jpeg.identifier as CFString,
        1,
        nil
    ) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
    #else
    return nil
    #endif
}

@main
struct GemmaBench {
    static func main() {
        do {
            try run()
        } catch {
            fputs("BENCH FAILED: \(error)\n", stderr)
            exit(1)
        }
    }

    static func run() throws {
        let opts = try parseArgs(CommandLine.arguments)
        let backend: GemmaBackend = opts.useCPU ? .cpu : .gpu
        let allowBenchWindow = opts.window > GemmaEngine.maxProductionWindow
        let modelURL = URL(fileURLWithPath: opts.modelPath)

        let sampler = FootprintSampler()
        sampler.start()
        defer { sampler.stop() }

        let loadStart = DispatchTime.now().uptimeNanoseconds
        let engine = try GemmaEngine(
            modelURL: modelURL,
            window: opts.window,
            backend: backend,
            residency: GemmaEngine.resolveDefaultResidency(),
            maxSessions: 2,
            allowBenchmarkWindow: allowBenchWindow
        )
        let loadMs = Int((DispatchTime.now().uptimeNanoseconds - loadStart) / 1_000_000)
        print("[LOAD] backend=\(backend.rawValue) requestedWindow=\(opts.window) loadMs=\(loadMs) peakMiB=\(sampler.peakMiB)")

        var failures: [String] = []
        func expect(_ condition: Bool, _ msg: String) {
            if !condition {
                fputs("ASSERT FAILED: \(msg)\n", stderr)
                failures.append(msg)
            }
        }

        // Default smoke test if no specific suite flags were passed
        let anySuite = opts.runKV || opts.runLimits || opts.runCancel || opts.runImage
            || opts.audioPath != nil || opts.runTools || opts.runLong || opts.runSwitch
            || opts.runHistory || opts.runReload

        if !anySuite {
            let res = try timedGenerate(
                engine: engine,
                label: "SMOKE",
                messages: [GemmaMessage(role: .user, text: "Reply with the single word: OK")],
                maxTokens: 16,
                temperature: 0.0,
                sampler: sampler
            )
            expect(res.reply.text.uppercased().contains("OK"), "smoke reply expected OK, got \(res.reply.text)")
        }

        if opts.runKV {
            let codeA = randomCode()
            let codeB = randomCode()
            let codeC = randomCode()
            let fillerTokens = opts.runLong ? max(1500, opts.window - 384) : 1500
            let fillerA = fillerText(approxTokens: fillerTokens)

            let sysA = GemmaMessage(role: .system, text: "You are a precise memory assistant.")
            let userA1 = GemmaMessage(
                role: .user,
                text: "Remember secret code A=\(codeA).\n\(fillerA)\nReply with only: OK"
            )
            let rA1 = try timedGenerate(
                engine: engine, label: "KV-A1",
                messages: [sysA, userA1],
                maxTokens: 32, temperature: 0.0, sessionID: "sessA", sampler: sampler
            )
            expect(rA1.reply.cachedTokens == 0, "A1 should be cold")

            let userB1 = GemmaMessage(
                role: .user,
                text: "Remember secret code B=\(codeB). Reply with only: OK"
            )
            let rB1 = try timedGenerate(
                engine: engine, label: "KV-B1",
                messages: [sysA, userB1],
                maxTokens: 32, temperature: 0.0, sessionID: "sessB", sampler: sampler
            )
            expect(rB1.reply.cachedTokens == 0, "B1 should be cold")

            // Alternate A -> B -> A
            let histA2 = [
                sysA, userA1,
                GemmaMessage(role: .assistant, text: rA1.reply.text),
                GemmaMessage(role: .user, text: "What was secret code A? Reply with the code only."),
            ]
            let rA2 = try timedGenerate(
                engine: engine, label: "KV-A2-HIT",
                messages: histA2,
                maxTokens: 32, temperature: 0.0, sessionID: "sessA", sampler: sampler
            )
            expect(rA2.reply.text.contains(codeA), "A2 expected \(codeA), got \(rA2.reply.text)")
            expect(rA2.reply.cachedTokens > 0, "A2 should hit KV cache")
            expect((1...64).contains(rA2.reply.prefilledTokens), "A2 prefilled expected 1...64, got \(rA2.reply.prefilledTokens)")

            let histB2 = [
                sysA, userB1,
                GemmaMessage(role: .assistant, text: rB1.reply.text),
                GemmaMessage(role: .user, text: "What was secret code B? Reply with the code only."),
            ]
            let rB2 = try timedGenerate(
                engine: engine, label: "KV-B2-HIT",
                messages: histB2,
                maxTokens: 32, temperature: 0.0, sessionID: "sessB", sampler: sampler
            )
            expect(rB2.reply.text.contains(codeB), "B2 expected \(codeB), got \(rB2.reply.text)")
            expect(rB2.reply.cachedTokens > 0, "B2 should hit KV cache")
            expect((1...64).contains(rB2.reply.prefilledTokens), "B2 prefilled expected 1...64, got \(rB2.reply.prefilledTokens)")

            // Touch A, then insert C (evicts oldest idle = B), then revisit A (hit) and B (cold)
            let histA3 = histA2 + [
                GemmaMessage(role: .assistant, text: rA2.reply.text),
                GemmaMessage(role: .user, text: "Repeat secret code A."),
            ]
            let rA3 = try timedGenerate(
                engine: engine, label: "KV-A3-TOUCH",
                messages: histA3,
                maxTokens: 32, temperature: 0.0, sessionID: "sessA", sampler: sampler
            )
            expect(rA3.reply.cachedTokens > 0, "A3 should hit")

            let _ = try timedGenerate(
                engine: engine, label: "KV-C1-EVICT-B",
                messages: [sysA, GemmaMessage(role: .user, text: "Remember C=\(codeC). Reply OK.")],
                maxTokens: 16, temperature: 0.0, sessionID: "sessC", sampler: sampler
            )

            let histA4 = histA3 + [
                GemmaMessage(role: .assistant, text: rA3.reply.text),
                GemmaMessage(role: .user, text: "Confirm secret code A once more."),
            ]
            let rA4 = try timedGenerate(
                engine: engine, label: "KV-A4-STILL-HIT",
                messages: histA4,
                maxTokens: 32, temperature: 0.0, sessionID: "sessA", sampler: sampler
            )
            expect(rA4.reply.cachedTokens > 0, "A4 should still hit after C evicted B")
            expect(rA4.reply.text.contains(codeA), "A4 expected \(codeA)")

            let histB3 = histB2 + [
                GemmaMessage(role: .assistant, text: rB2.reply.text),
                GemmaMessage(role: .user, text: "Repeat secret code B."),
            ]
            let rB3 = try timedGenerate(
                engine: engine, label: "KV-B3-COLD",
                messages: histB3,
                maxTokens: 32, temperature: 0.0, sessionID: "sessB", sampler: sampler
            )
            expect(rB3.reply.cachedTokens == 0, "B3 must be cold after eviction")
            expect(rB3.reply.text.contains(codeB), "B3 expected \(codeB)")

            // No session tag -> cold
            let rNoTag = try timedGenerate(
                engine: engine, label: "KV-NO-TAG-COLD",
                messages: histB3,
                maxTokens: 32, temperature: 0.0, sessionID: nil, sampler: sampler
            )
            expect(rNoTag.reply.cachedTokens == 0, "nil sessionID must be cold")

            // Explicit discard -> cold
            engine.discardConversation()
            let rDiscarded = try timedGenerate(
                engine: engine, label: "KV-DISCARDED-COLD",
                messages: histB3,
                maxTokens: 32, temperature: 0.0, sessionID: "sessB", sampler: sampler
            )
            expect(rDiscarded.reply.cachedTokens == 0, "discarded session must be cold")
        }

        if opts.runLimits {
            // 3-token truncation
            let rShort = try timedGenerate(
                engine: engine, label: "LIMITS-3TOK",
                messages: [GemmaMessage(role: .user, text: "Write a 200-word essay about mountains.")],
                maxTokens: 3, temperature: 0.0, sampler: sampler
            )
            expect(rShort.reply.finishReason == .length, "3-token cap should finish with length, got \(rShort.reply.finishReason)")

            // Recovery turn after truncation
            let rRec = try timedGenerate(
                engine: engine, label: "LIMITS-RECOVER",
                messages: [GemmaMessage(role: .user, text: "Reply with the single word: READY")],
                maxTokens: 16, temperature: 0.0, sampler: sampler
            )
            expect(rRec.reply.text.uppercased().contains("READY"), "recovery turn expected READY")
        }

        if opts.runCancel {
            let seenChunkBox = LockedBox<Bool>(false)
            do {
                _ = try engine.generate(
                    messages: [GemmaMessage(role: .user, text: "Count from 1 to 200 slowly, one number per line.")],
                    maxTokens: 256,
                    temperature: 0.0,
                    sessionID: "sessCancel",
                    shouldContinue: {
                        seenChunkBox.withLock { !$0 }
                    },
                    onChunk: { chunk in
                        guard !chunk.isEmpty else { return }
                        seenChunkBox.withLock { $0 = true }
                    }
                )
                expect(false, "cancel test should have thrown GemmaError.cancelled")
            } catch GemmaError.cancelled {
                print("[CANCEL] cancelled cleanly, peakMiB=\(sampler.peakMiB)")
            }
            // Verify engine recovers cleanly after cancellation
            let rPost = try timedGenerate(
                engine: engine, label: "CANCEL-RECOVER",
                messages: [GemmaMessage(role: .user, text: "Reply OK.")],
                maxTokens: 16, temperature: 0.0, sessionID: "sessCancel", sampler: sampler
            )
            expect(rPost.reply.cachedTokens == 0, "cancelled session must not be cached")
        }

        if opts.runImage {
            if let jpeg = makeSyntheticRedJPEG() {
                let msg = GemmaMessage(role: .user, parts: [
                    .image(jpeg, mimeType: "image/jpeg"),
                    .text("What is the dominant color in this image? Reply in one word."),
                ])
                let rImg = try timedGenerate(
                    engine: engine, label: "IMAGE",
                    messages: [msg],
                    maxTokens: 32, temperature: 0.0, sampler: sampler
                )
                expect(!rImg.reply.text.isEmpty, "image reply should be non-empty")
            } else {
                expect(false, "failed to synthesize test JPEG")
            }
        }

        if let audioPath = opts.audioPath {
            let wavData = try Data(contentsOf: URL(fileURLWithPath: audioPath))
            let msg = GemmaMessage(role: .user, parts: [.audio(wavData, mimeType: "audio/wav")])
            let rAud = try timedGenerate(
                engine: engine, label: "AUDIO",
                messages: [msg],
                maxTokens: 64, temperature: 0.0, sampler: sampler
            )
            expect(!rAud.reply.text.isEmpty, "audio reply should be non-empty")
            print("[AUDIO-TEXT] \(rAud.reply.text)")
        }

        if opts.runTools {
            let weatherTool = GemmaTool(
                name: "get_weather",
                description: "Get current weather for a city.",
                parametersJSON: #"{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}"#
            )
            let rTool1 = try timedGenerate(
                engine: engine, label: "TOOLS-CALL",
                messages: [GemmaMessage(role: .user, text: "Call get_weather for Tokyo now.")],
                tools: [weatherTool],
                maxTokens: 128, temperature: 0.0, sampler: sampler
            )
            if let call = rTool1.reply.toolCalls.first {
                let rTool2 = try timedGenerate(
                    engine: engine, label: "TOOLS-FINAL",
                    messages: [
                        GemmaMessage(role: .user, text: "Call get_weather for Tokyo now."),
                        GemmaMessage(role: .assistant, parts: [], toolCalls: [call]),
                        GemmaMessage(toolResponseID: call.id, name: call.name, responseJSON: #"{"temp_c":22,"condition":"sunny"}"#),
                    ],
                    tools: [weatherTool],
                    maxTokens: 64, temperature: 0.0, sampler: sampler
                )
                expect(rTool2.reply.text.contains("22") || rTool2.reply.text.lowercased().contains("sunny"), "tool final answer should reflect tool output")
            } else {
                expect(false, "expected tool call, got text: \(rTool1.reply.text)")
            }
        }

        if opts.runSwitch {
            for i in 1...100 {
                let tag = "SW\(i)_\(randomCode(4))"
                let r = try timedGenerate(
                    engine: engine, label: "SWITCH-\(i)",
                    messages: [GemmaMessage(role: .user, text: "Repeat exactly: \(tag)")],
                    maxTokens: 24, temperature: 0.0, sessionID: "sw_\(i)", sampler: sampler
                )
                expect(r.reply.text.contains(tag), "switch \(i) expected \(tag)")
            }
        }

        if opts.runHistory {
            let code = randomCode()
            let r = try timedGenerate(
                engine: engine, label: "HISTORY",
                messages: [
                    GemmaMessage(role: .user, text: "My token is \(code)."),
                    GemmaMessage(role: .assistant, text: "Noted, your token is \(code)."),
                    GemmaMessage(role: .user, text: "What is my token?"),
                ],
                maxTokens: 32, temperature: 0.0, sampler: sampler
            )
            expect(r.reply.text.contains(code), "history recall expected \(code)")
        }

        if opts.runReload {
            engine.close()
            for i in 1...20 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let e = try GemmaEngine(
                    modelURL: modelURL,
                    window: opts.window,
                    backend: backend,
                    residency: GemmaEngine.resolveDefaultResidency(),
                    maxSessions: 2,
                    allowBenchmarkWindow: allowBenchWindow
                )
                let ms = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
                print("[RELOAD-\(i)] loadMs=\(ms) peakMiB=\(sampler.peakMiB)")
                e.close()
            }
        }

        if !failures.isEmpty {
            fputs("BENCH COMPLETED WITH \(failures.count) FAILURE(S)\n", stderr)
            exit(1)
        }
        print("[BENCH-PASS] peakMiB=\(sampler.peakMiB)")
    }
}
