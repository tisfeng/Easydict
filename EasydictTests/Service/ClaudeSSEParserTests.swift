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

// MARK: - ClaudeSSEParserTests

/// Unit tests for Claude SSE event normalization and parsing.
@Suite("Claude SSE Parser", .tags(.unit))
struct ClaudeSSEParserTests {
    // MARK: Internal

    @Test("Extracts single LF and CRLF events", arguments: ["\n", "\r\n"])
    func extractsSingleEvent(lineSeparator: String) {
        let extracted = ClaudeSSEParser.extractCompleteEvents(from: contentDeltaEvent(
            text: "Hello",
            lineSeparator: lineSeparator
        ))
        #expect(extracted.events == [normalizedContentDeltaEvent(text: "Hello")])
        #expect(extracted.remainingBuffer.isEmpty)
    }

    @Test("Preserves a trailing carriage return across chunk boundaries")
    func preservesTrailingCarriageReturnAcrossChunks() {
        let firstChunk = "event: content_block_delta\r"
        let secondChunk = "\ndata: \(contentDeltaPayload(text: "Hello"))\r\n\r\n"

        let firstPass = ClaudeSSEParser.extractCompleteEvents(from: firstChunk)
        #expect(firstPass.events.isEmpty && firstPass.remainingBuffer == firstChunk)

        let secondPass = ClaudeSSEParser.extractCompleteEvents(from: firstPass.remainingBuffer + secondChunk)
        #expect(secondPass.events == [normalizedContentDeltaEvent(text: "Hello")] && secondPass.remainingBuffer.isEmpty)
    }

    @Test("Extracts multiple CRLF-delimited events from one buffer")
    func extractsMultipleCRLFEvents() {
        let buffer = contentDeltaEvent(text: "Hello", lineSeparator: "\r\n")
            + contentDeltaEvent(text: "World", lineSeparator: "\r\n")
        let extracted = ClaudeSSEParser.extractCompleteEvents(from: buffer)
        #expect(extracted.events == [
            normalizedContentDeltaEvent(text: "Hello"),
            normalizedContentDeltaEvent(text: "World"),
        ])
        #expect(extracted.remainingBuffer.isEmpty)
    }

    @Test("Recognizes error events after CRLF normalization")
    func recognizesErrorEventsAfterNormalization() {
        let payload = #"{"type":"error","error":{"type":"invalid_request_error","message":"Claude request failed"}}"#
        let extracted = ClaudeSSEParser.extractCompleteEvents(from: "event: error\r\ndata: \(payload)\r\n\r\n")
        #expect(extracted.events.count == 1 && extracted.remainingBuffer.isEmpty)

        do {
            _ = try ClaudeSSEParser.parseEvent(extracted.events[0])
            Issue.record("Expected Claude SSE error event to throw QueryError.")
        } catch let error as QueryError {
            #expect(error.type == .api && error.errorDataMessage == "Claude request failed")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Reports a token limit after text but accepts a normal stop")
    func checksMessageStopReason() throws {
        let partial = normalizedContentDeltaEvent(text: "Hello")
        let limit = """
        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}
        """
        #expect(try ClaudeSSEParser.parseEvent(partial) == "Hello")
        let error = #expect(throws: QueryError.self) {
            try ClaudeSSEParser.parseEvent(limit)
        }
        #expect(error?.type == .outputLimitExceeded)
        let normal = limit.replacingOccurrences(of: "max_tokens", with: "end_turn")
        #expect(try ClaudeSSEParser.parseEvent(normal) == nil)
    }

    // MARK: Private

    private func contentDeltaPayload(text: String) -> String {
        #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}"#
    }

    private func contentDeltaEvent(text: String, lineSeparator: String) -> String {
        "event: content_block_delta\(lineSeparator)data: \(contentDeltaPayload(text: text))\(lineSeparator)\(lineSeparator)"
    }

    private func normalizedContentDeltaEvent(text: String) -> String {
        "event: content_block_delta\ndata: \(contentDeltaPayload(text: text))"
    }
}
