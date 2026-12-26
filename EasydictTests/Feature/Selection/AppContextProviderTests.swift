//
//  AppContextProviderTests.swift
//  EasydictTests
//  Created by tisfeng on 2026/12/14.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

// MARK: - AppContextProviderTests

@Suite("Selection URL tracking", .tags(.utilities, .unit))
struct AppContextProviderTests {
    @Test("A new selection clears the previous URL even when its lookup never completes")
    func clearsPreviousURL() {
        let provider = AppContextProvider()
        let first = provider.beginSelectionURLRequest()
        provider.recordSelectionURL("https://a.example", requestID: first)
        #expect(provider.browserTabURLString == "https://a.example")

        _ = provider.beginSelectionURLRequest()
        #expect(provider.browserTabURLString == nil)
    }

    @Test("Late URL results cannot populate or overwrite a newer selection")
    func ignoresLateResults() {
        let provider = AppContextProvider()
        let first = provider.beginSelectionURLRequest()
        let second = provider.beginSelectionURLRequest()
        provider.recordSelectionURL("https://a.example", requestID: first)
        #expect(provider.browserTabURLString == nil)

        provider.recordSelectionURL("https://b.example", requestID: second)
        provider.recordSelectionURL("https://a.example", requestID: first)
        #expect(provider.browserTabURLString == "https://b.example")
    }
}
