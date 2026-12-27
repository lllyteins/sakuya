import Foundation
import XCTest
@testable import GemmaRuntime

final class TurnTests: XCTestCase {

    // MARK: - 1. Pre-allocation Window & Parameter Rejection

    func testProductionWindowRejectedBeforeAllocation() {
        let missingDir = URL(fileURLWithPath: "/nonexistent/gemma/model/dir")

        for badWindow in [-100, 0, 32_001, 32_768, 65_536, 128_000] {
            XCTAssertThrowsError(
                try GemmaEngine(directory: missingDir, window: badWindow),
                "Window \(badWindow) must be rejected before checking model path or allocating engine"
            ) { error in
                XCTAssertEqual(error as? GemmaError, GemmaError.invalidWindow(badWindow))
            }
        }

        // Valid window should proceed past window validation and fail with modelNotFound on missingDir.
        XCTAssertThrowsError(try GemmaEngine(directory: missingDir, window: 32_000)) { error in
            if case GemmaError.modelNotFound = error {
                // expected
            } else {
                XCTFail("Expected modelNotFound for valid window 32000, got \(error)")
            }
        }
    }

    func testGenerationParameterValidation() {
        XCTAssertNoThrow(
            try GemmaEngine.validateGenerationParameters(
                window: 32_000, maxTokens: 768, temperature: 0.7
            )
        )
        XCTAssertNoThrow(
            try GemmaEngine.validateGenerationParameters(
                window: 32_000, maxTokens: 31_999, temperature: 0.0
            )
        )

        // maxTokens <= 0 or >= 32_000 rejected
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: 0, temperature: 0.5)
        )
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: -1, temperature: 0.5)
        )
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: 32_000, temperature: 0.5)
        )

        // Non-finite temperatures rejected
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: 64, temperature: .nan)
        )
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: 64, temperature: .infinity)
        )
        XCTAssertThrowsError(
            try GemmaEngine.validateGenerationParameters(window: 32_000, maxTokens: 64, temperature: -.infinity)
        )

        // Benchmark SPI allows > 32_000 only when explicitly enabled
        XCTAssertNoThrow(
            try GemmaEngine.validateWindow(65_536, allowBenchmarkWindow: true)
        )
        XCTAssertThrowsError(
            try GemmaEngine.validateWindow(0, allowBenchmarkWindow: true)
        )
    }

    // MARK: - 2. Tool Pairing & Validation

    func testValidToolCallAndResponsePairing() throws {
        let tools = [
            GemmaTool(
                name: "record_note",
                description: "Record a family note",
                parametersJSON: #"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}"#
            ),
            GemmaTool(
                name: "search_notes",
                description: "Search notes",
                parametersJSON: #"{"type":"object","properties":{"q":{"type":"string"}}}"#
            ),
        ]

        let messages: [GemmaMessage] = [
            GemmaMessage(role: .system, text: "You are a family assistant."),
            GemmaMessage(role: .user, text: "Save milk and check bread."),
            GemmaMessage(
                role: .assistant,
                parts: [],
                toolCalls: [
                    GemmaToolCall(id: "call_1", name: "record_note", argumentsJSON: #"{"text":"milk"}"#),
                    GemmaToolCall(id: "call_2", name: "search_notes", argumentsJSON: #"{"q":"bread"}"#),
                ]
            ),
            GemmaMessage(toolResponseID: "call_1", name: "record_note", responseJSON: #"{"ok":true}"#),
            GemmaMessage(toolResponseID: "call_2", name: "search_notes", responseJSON: #"{"hits":[]}"#),
        ]

        let prepared = try GemmaEngine.prepareTurn(messages: messages, tools: tools)
        XCTAssertNotNil(prepared.systemContentsJSON)
        XCTAssertNotNil(prepared.toolsJSON)
        XCTAssertFalse(prepared.hasMedia)
        XCTAssertFalse(prepared.lastRoleIsUser)
        XCTAssertEqual(prepared.declaredToolNames, Set(["record_note", "search_notes"]))

        // Contiguous tool responses should be merged into a single final tool message
        let lastObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(prepared.lastMessageJSON.utf8)) as? [String: Any]
        )
        XCTAssertEqual(lastObj["role"] as? String, "tool")
        let content = try XCTUnwrap(lastObj["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "tool_response")
        XCTAssertEqual(content[0]["id"] as? String, "call_1")
        XCTAssertEqual(content[1]["id"] as? String, "call_2")
    }

    func testRejectsInvalidOrphanDuplicateAndUnbalancedTools() {
        let declared = [
            GemmaTool(name: "ping", description: "Ping", parametersJSON: #"{"type":"object"}"#),
        ]

        // Duplicate tool declarations rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [GemmaMessage(role: .user, text: "hi")],
                tools: [
                    GemmaTool(name: "ping", parametersJSON: #"{"type":"object"}"#),
                    GemmaTool(name: "ping", parametersJSON: #"{"type":"object"}"#),
                ]
            )
        )

        // Undeclared tool call rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [
                    GemmaMessage(role: .user, text: "hi"),
                    GemmaMessage(
                        role: .assistant,
                        parts: [],
                        toolCalls: [GemmaToolCall(id: "c1", name: "unknown_tool", argumentsJSON: "{}")]
                    ),
                    GemmaMessage(toolResponseID: "c1", name: "unknown_tool", responseJSON: "{}"),
                ],
                tools: declared
            )
        )

        // Orphan tool response (no preceding tool call) rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [
                    GemmaMessage(role: .user, text: "hi"),
                    GemmaMessage(toolResponseID: "orphan_1", name: "ping", responseJSON: "{}"),
                ],
                tools: declared
            )
        )

        // Duplicate tool response for same ID rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [
                    GemmaMessage(role: .user, text: "hi"),
                    GemmaMessage(
                        role: .assistant,
                        parts: [],
                        toolCalls: [GemmaToolCall(id: "c1", name: "ping", argumentsJSON: "{}")]
                    ),
                    GemmaMessage(toolResponseID: "c1", name: "ping", responseJSON: #"{"ok":1}"#),
                    GemmaMessage(toolResponseID: "c1", name: "ping", responseJSON: #"{"ok":2}"#),
                ],
                tools: declared
            )
        )

        // Unbalanced tool call (missing response for c2) rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [
                    GemmaMessage(role: .user, text: "hi"),
                    GemmaMessage(
                        role: .assistant,
                        parts: [],
                        toolCalls: [
                            GemmaToolCall(id: "c1", name: "ping", argumentsJSON: "{}"),
                            GemmaToolCall(id: "c2", name: "ping", argumentsJSON: "{}"),
                        ]
                    ),
                    GemmaMessage(toolResponseID: "c1", name: "ping", responseJSON: "{}"),
                ],
                tools: declared
            )
        )

        // Tool response smuggled inside user message rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [
                    GemmaMessage(role: .user, parts: [.toolResponse(id: "c1", name: "ping", responseJSON: "{}")]),
                ],
                tools: declared
            )
        )
    }

    // MARK: - 3. Image + Text and Audio-Only Multimodal Turns

    func testImagePlusTextTurn() throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let prepared = try GemmaEngine.prepareTurn(
            messages: [
                GemmaMessage(role: .user, parts: [
                    .image(fakeJPEG, mimeType: "image/jpeg"),
                    .text("Describe this photo."),
                ]),
            ],
            tools: []
        )

        XCTAssertTrue(prepared.hasMedia)
        XCTAssertTrue(prepared.lastRoleIsUser)
        let lastObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(prepared.lastMessageJSON.utf8)) as? [String: Any]
        )
        let content = try XCTUnwrap(lastObj["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "image")
        XCTAssertEqual(content[0]["blob"] as? String, fakeJPEG.base64EncodedString())
        XCTAssertEqual(content[1]["type"] as? String, "text")
        XCTAssertEqual(content[1]["text"] as? String, "Describe this photo.")

        // Empty image data rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [GemmaMessage(role: .user, parts: [.image(Data(), mimeType: "image/jpeg")])],
                tools: []
            )
        )
    }

    func testAudioOnlyTurnWithoutForcedText() throws {
        let fakeWAV = Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVEfmt ".utf8)
        let prepared = try GemmaEngine.prepareTurn(
            messages: [
                GemmaMessage(role: .user, parts: [.audio(fakeWAV, mimeType: "audio/wav")]),
            ],
            tools: []
        )

        XCTAssertTrue(prepared.hasMedia)
        XCTAssertTrue(prepared.lastRoleIsUser)
        let lastObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(prepared.lastMessageJSON.utf8)) as? [String: Any]
        )
        let content = try XCTUnwrap(lastObj["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"] as? String, "audio")
        XCTAssertEqual(content[0]["blob"] as? String, fakeWAV.base64EncodedString())

        // Empty audio data rejected
        XCTAssertThrowsError(
            try GemmaEngine.prepareTurn(
                messages: [GemmaMessage(role: .user, parts: [.audio(Data(), mimeType: "audio/wav")])],
                tools: []
            )
        )
    }

    // MARK: - 4. Repetition Loop & Session Signature Invariants

    func testRepetitionLoopDetection() {
        let unit = ["a", "b", "c", "d", "e", "f"]
        XCTAssertFalse(GemmaEngine.hasRepetitionLoop(unit + unit))
        XCTAssertTrue(GemmaEngine.hasRepetitionLoop(["x", "y"] + unit + unit + unit))
        XCTAssertFalse(GemmaEngine.hasRepetitionLoop(unit + unit + ["a", "b", "c", "d", "e", "Z"]))
    }

    func testSessionSignatureSensitivity() throws {
        let prefix1: [[String: Any]] = [
            ["role": "user", "content": [["type": "text", "text": "hello"]]],
        ]
        let prefix2: [[String: Any]] = [
            ["role": "user", "content": [["type": "text", "text": "hello "]]],
        ]

        let sigBase = try GemmaEngine.computeSessionSignature(
            owner: "assistant:abc", temperature: 0.7, maxTokens: 768, tools: [], prefix: prefix1
        )
        let sigSame = try GemmaEngine.computeSessionSignature(
            owner: "assistant:abc", temperature: 0.7, maxTokens: 768, tools: [], prefix: prefix1
        )
        let sigDiffSpace = try GemmaEngine.computeSessionSignature(
            owner: "assistant:abc", temperature: 0.7, maxTokens: 768, tools: [], prefix: prefix2
        )
        let sigDiffOwner = try GemmaEngine.computeSessionSignature(
            owner: "tavern:abc", temperature: 0.7, maxTokens: 768, tools: [], prefix: prefix1
        )
        let sigDiffTemp = try GemmaEngine.computeSessionSignature(
            owner: "assistant:abc", temperature: 0.0, maxTokens: 768, tools: [], prefix: prefix1
        )

        XCTAssertEqual(sigBase, sigSame)
        XCTAssertNotEqual(sigBase, sigDiffSpace, "Trailing whitespace must not be trimmed away")
        XCTAssertNotEqual(sigBase, sigDiffOwner)
        XCTAssertNotEqual(sigBase, sigDiffTemp)
    }
}
