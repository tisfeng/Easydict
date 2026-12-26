//
//  OCRFormulaImageTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/11/11.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

// MARK: - OCRFormulaImageTests

@Suite("Formula image OCR")
struct OCRFormulaImageTests {
    @Test("Apple OCR recognizes the text around the formula")
    func appleRecognizesFormulaImage() async throws {
        let image = try NSImage.loadTestImage(named: "ocr-en-formula.png")
        let result = try #require(try await AppleService.shared.ocr(image, from: .english, to: .auto))
        #expect(result.mergedText.localizedCaseInsensitiveContains("Formula translation test"))
        #expect(result.mergedText.contains("EDLUNA-4736"))
    }

    @Test("Only explicitly supported services expose OCR")
    func advertisedOCRCapabilities() {
        #expect(AppleService.shared.supportsOCR())
        #expect(CodexService().supportsOCR())
        #expect(OpenAIService().supportsOCR())
        #expect(DeepSeekService().supportsOCR())
        #expect(!DoubaoService().supportsOCR())
        #expect(!BuiltInAIService().supportsOCR())
        #expect(!TokenHubService().supportsOCR())
        #expect(ClaudeService().supportsOCR())
        #expect(CustomOpenAIService().supportsOCR())
        #expect(GeminiService().supportsOCR())
    }

    @Test(
        "Transcribe the formula fixture through the image-capable CLIs",
        .tags(.requiresLocalEnvironment),
        .serialized,
        arguments: [ServiceType.claudeCode, .gitHubCopilot, .antigravityCLI]
    )
    func cliFormula(_ type: ServiceType) async throws {
        let service = try #require(QueryServiceFactory.shared.service(withTypeId: type.rawValue) as? CLIService)
        await service.cliCatalogStore.ensureCacheLoaded()
        let image = try NSImage.loadTestImage(named: "ocr-en-formula.png")
        let result = try #require(try await service.ocr(image, from: .english, to: .auto))
        #expect(result.mergedText.contains("EDLUNA-4736"))
    }
}
