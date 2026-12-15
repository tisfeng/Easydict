//
//  ResultRowTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

@MainActor
@Suite("Query result lifetime", .tags(.unit))
struct ResultRowTests {
    @Test("Folding the row during an incremental translation preserves selection and the next chunk")
    func collapseDuringTranslation() throws {
        let service = AppleService()
        let row = ResultRowState(service: service, onlyService: true)
        let cell = ResultCardView(frame: NSRect(x: 0, y: 0, width: 504, height: 300))
        row.result.translatedResults = ["A long translation.\n译文内容应保持原样。"]
        row.result.isShowing = true
        cell.display(row)
        let body = try #require(cell.subviews.compactMap { $0 as? ResultContentView }.first)
        let text = try #require(body.subviews.compactMap { $0 as? NSTextView }.first { !$0.isHidden })
        let selection = NSRange(location: 2, length: 4)
        text.setSelectedRange(selection)
        row.toggle()
        cell.updateExpandedState()
        row.toggle()
        cell.updateExpandedState()
        #expect(text.selectedRange() == selection && text.superview === body)
        row.result.translatedResults = ["Updated output."]
        cell.display(row)
        #expect(text.string == "Updated output.")
    }

    @Test("Stopping preserves Markdown until a new query resets the result")
    func replacementClearsPresentation() {
        let service = AppleService()
        let row = ResultRowState(service: service, onlyService: true)
        let result = row.result
        let original = row.markdown
        row.toggleMarkdown()
        #expect(row.markdown != original)
        service.startQueryStream(service.queryModel) { _, _ in }
        row.stop()
        row.synchronize()
        #expect(row.markdown != original)
        service.resetServiceResult()
        row.synchronize()
        #expect(row.result === result && row.markdown == original)
    }

    @Test("An old WebKit navigation cannot deliver dictionary text to a replacement query")
    func replacingDictionaryEntry() async throws {
        let service = MDictService()
        let row = ResultRowState(service: service, onlyService: true)
        defer { row.discardDocument() }
        let path = try #require(Bundle.main.url(forResource: "MDictEntryScript", withExtension: "js"))
        let script = try String(contentsOf: path, encoding: .utf8)
        func render(_ text: String) {
            row.synchronize()
            row.result.isShowing = true
            row.result.htmlString = "<html><head><script>\(script)</script></head><body>\(text)</body></html>"
            _ = row.dictionaryView(width: 384)
        }
        render("Obsolete definition")
        service.resetServiceResult()
        render("Replacement definition")
        let end = ContinuousClock.now + .seconds(6)
        while row.result.copiedText == nil, !row.dictionaryFailed, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(row.result.copiedText?.trim() == "Replacement definition")
        #expect(row.documentHeight > 0 && !row.awaitingDictionary)
    }
}
