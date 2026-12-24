//
//  ClaudeSSEParserTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/4/8.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

/// Unit tests for Claude SSE event normalization and parsing.
@Suite("Claude SSE Parser", .tags(.unit))
struct ClaudeSSEParserTests {
    @Test("Extracts text from a normalized content delta")
    func contentDelta() throws {
        let payload = #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}"#
        let text = try ClaudeSSEParser.parseEvent("event: content_block_delta\ndata: \(payload)")
        #expect(text == "Hello")
    }

    @Test("Propagates Claude error events")
    func errorEvent() {
        let payload = #"{"type":"error","error":{"type":"invalid_request_error","message":"Claude request failed"}}"#
        do {
            _ = try ClaudeSSEParser.parseEvent("event: error\ndata: \(payload)")
            Issue.record("Expected Claude SSE error event to throw QueryError.")
        } catch let error as QueryError {
            #expect(error.type == .api && error.errorDataMessage == "Claude request failed")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}
