//
//  CodexFormulaImageTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/11/11.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
@testable import Easydict
import os
import Testing

@Suite(.serialized, .tags(.requiresLocalEnvironment))
struct CodexFormulaImageTests {
    // MARK: Internal

    @Test
    func testRecognizesFormulaImage() async throws {
        let image = try NSImage.loadTestImage(named: "ocr-en-formula.png")
        let selected = try await configuredLocalModel()
        #expect(selected.supportsImages && selected.supportedReasoningEfforts.contains("low"))

        let result = try await withLocalCodexService(model: selected.id) { service in
            let deltaCount = OSAllocatedUnfairLock(initialState: 0)
            let response = try await service.ocr(image, from: .english, to: .auto, onDelta: { _ in
                deltaCount.withLock { $0 += 1 }
            })
            #expect(deltaCount.withLock { $0 } >= 1, "Expected real OCR streaming deltas")
            return try #require(response)
        }

        let text = result.mergedText
        let compact = text.filter { !$0.isWhitespace && $0 != "{" && $0 != "}" }
        #expect(text.contains("EDLUNA-4736") && (text.contains(#"\("#) || text.contains("$")))
        #expect(text.contains(#"\["#) || text.contains("$$"))
        #expect(compact.contains("p_7=53") && compact.contains("R_8=") && compact.contains("frac"))
        #expect(compact.contains("x_j^2+1"))
        #expect(compact.contains(#"\sqrt(n+3)"#) || compact.contains(#"\sqrtn+3"#))
        #expect(compact.contains(#"\tag8"#) || compact.contains("(8)"))
    }

    @Test
    @MainActor
    func testStreamsTranslationAndRendersClosedFormula() async throws {
        let selected = try await configuredLocalModel()
        // Leave enough prose after the formula to observe a nonterminal update on fast models.
        let source = "The normalized signal is calculated by the following equation.\n\n"
            + #"\[R_8 = \frac{x_j^2+1}{\sqrt{n+3}}\]"# + "\n\n"
            + "Here j is the sample index and n is the number of frames. Preserve the sample index "
            + "and retain the equation number when describing the procedure.\n\n"
            + "Each recording is divided into overlapping frames. The first and last frames are discarded "
            + "because the sensor may still be settling at the beginning of a recording or moving at the end. "
            + "The remaining frames are aligned by their timestamps before comparison. "
            + "When a timestamp is missing, the gap is reported separately so that the reader can distinguish "
            + "an interrupted recording from a period in which the measured signal stayed constant."
        let label = TranslationResultLabel(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        var updates = 0
        var renderedBeforeCompletion = false
        var finalText = ""

        try await withLocalCodexService(model: selected.id) { service in
            for try await result in service.translateStream(source, from: .english, to: .simplifiedChinese) {
                let text = result.translatedText ?? ""
                label.text = text
                if !result.isStreamFinished, !text.isEmpty {
                    updates += 1
                    label.textStorage?.enumerateAttribute(
                        .attachment,
                        in: NSRange(location: 0, length: label.string.utf16.count)
                    ) { value, _, _ in
                        if value is NSTextAttachment { renderedBeforeCompletion = true }
                    }
                }
                finalText = text
            }
        }

        #expect(updates > 1)
        #expect(renderedBeforeCompletion)
        #expect(finalText.contains("frac") && finalText.contains("x_j"))
    }

    // MARK: Private

    private func withLocalCodexService<T>(
        model: String,
        _ body: (CodexService) async throws -> T
    ) async throws
        -> T {
        let service = CodexService()
        service.uuid = UUID().uuidString
        let modelKey = service.modelKey
        let effortKey = service.cliEffortDefaultsKey
        defer { service.cancelStream(); Defaults.reset(modelKey, effortKey) }
        Defaults[modelKey] = model
        Defaults[effortKey] = "low"
        return try await body(service)
    }

    private func configuredLocalModel() async throws -> CLIModel {
        let server = CodexAppServer.shared
        let snapshot: CLIModelCatalogSnapshot
        do {
            snapshot = try await server.fetchModelCatalog()
        } catch CodexError.notInstalled {
            try Test.cancel("Install the Codex CLI before running this test")
        } catch CodexError.notLoggedIn {
            try Test.cancel("Run codex login or configure local Codex credentials before running this test")
        }
        let defaultID = CodexService().model
        let resolved = snapshot.models.first { $0.id == defaultID }
            ?? snapshot.models.first(where: \.isDefault)
            ?? snapshot.models.first
        return try #require(resolved)
    }
}
