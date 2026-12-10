import XCTest

@testable import SwiftSelect
@testable import SwiftSelectCore

final class AIModelSelectionTests: XCTestCase {
    func testParsesOllamaModelWithColonInModelTag() {
        let selection = AIModelSelection.parse("ollama:qwen2.5vl:72b")
        XCTAssertEqual(selection?.providerID, .ollama)
        XCTAssertEqual(selection?.modelName, "qwen2.5vl:72b")
    }

    func testParsesOpenRouterModelWithSlashInSlug() {
        let selection = AIModelSelection.parse("openrouter:google/gemini-2.5-flash")
        XCTAssertEqual(selection?.providerID, .openRouter)
        XCTAssertEqual(selection?.modelName, "google/gemini-2.5-flash")
    }

    func testParsesGoogleModel() {
        let selection = AIModelSelection.parse("google:gemini-3.5-flash-lite")
        XCTAssertEqual(selection?.providerID, .google)
        XCTAssertEqual(selection?.modelName, "gemini-3.5-flash-lite")
    }

    func testTrimsWhitespace() {
        let selection = AIModelSelection.parse("  ollama:qwen3.6:35b  ")
        XCTAssertEqual(selection?.providerID, .ollama)
        XCTAssertEqual(selection?.modelName, "qwen3.6:35b")
    }

    func testReturnsNilForUnknownProviderPrefix() {
        XCTAssertNil(AIModelSelection.parse("bogus:some-model"))
    }

    func testReturnsNilWhenNoColonPresent() {
        XCTAssertNil(AIModelSelection.parse("qwen3.6:35b".replacingOccurrences(of: ":", with: "")))
    }

    func testReturnsNilForEmptyModelName() {
        XCTAssertNil(AIModelSelection.parse("ollama:"))
    }

    func testParsesFoundationModelPreset() {
        let selection = AIModelSelection.parse("foundation:apple")
        XCTAssertEqual(selection?.providerID, .foundation)
        XCTAssertEqual(selection?.modelName, "apple")
    }

    func testAllPresetsParseSuccessfully() {
        for preset in AIModelSelection.presets {
            XCTAssertNotNil(AIModelSelection.parse(preset), "failed to parse preset: \(preset)")
        }
    }

    func testFirstPresetIsDefaultAIModelText() {
        XCTAssertEqual(AIModelSelection.presets.first, "google:gemini-3.1-flash-lite")
    }
}
