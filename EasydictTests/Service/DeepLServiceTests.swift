//
//  DeepLServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/8/15.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - DeepLServiceTests

/// Verifies the DeepL service behavior and response contracts.
@Suite("DeepL Service")
struct DeepLServiceTests {
    @Test("Validates DeepL service through a real translation", .tags(.integration))
    func validatesDeepLService() async {
        let result = await DeepLService().validate()
        #expect(
            result.error == nil,
            "DeepL service validation failed: \(result.error?.localizedDescription ?? "unknown error")"
        )
        #expect(result.translatedText?.isEmpty == false)
    }

    @Test("Parses App Store lookup version and rejects unrelated or malformed versions", .tags(.unit))
    func appStoreVersionParsing() {
        let validData = Data("""
        {"resultCount":1,"results":[{"trackId":1552407475,
        "bundleId":"com.linguee.DeepLMobileTranslator","artistName":"DeepL SE","version":"26.52"}]}
        """.utf8)
        let otherAppData = Data("""
        {"resultCount":1,"results":[{"trackId":1,"bundleId":"com.example.other","artistName":"Other","version":"26.52"}]}
        """.utf8)
        #expect(DeepLAppStoreVersionParser.version(from: validData) == "26.52")
        #expect(DeepLAppStoreVersionParser.version(from: otherAppData) == nil)
        #expect(DeepLAppStoreVersionParser.isValidVersion("26.52"))
        #expect(DeepLAppStoreVersionParser.isValidVersion("26.52.1"))
        #expect(!DeepLAppStoreVersionParser.isValidVersion("26/52"))
        #expect(!DeepLAppStoreVersionParser.isValidVersion("26.52\r\nInjected: true"))
    }

    @Test("Decodes oneshot response and preserves official response whitespace", .tags(.unit))
    func officialResponseParsing() throws {
        let data = Data(#"{"translations":[{"detected_source_language":"EN","text":"你好"}]}"#.utf8)
        let response = try JSONDecoder().decode(DeepLOfficialResponse.self, from: data)
        #expect(response.translations?.first?.detectedSourceLanguage == "EN")
        #expect(response.translations?.first?.text == "你好")

        let translatedResults = try #require(DeepLService()
            .parseOfficialResponse(["translations": [["text": "\n  Hello\n"]]]))
        #expect(translatedResults == ["", "  Hello", ""])
    }
}
