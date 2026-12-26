//
//  ClaudeSSEParser.swift
//  Easydict
//
//  Created by tisfeng on 2026/4/8.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Parser utilities for Claude SSE payload extraction.
enum ClaudeSSEParser {
    // MARK: Internal

    /// Parses a single Claude SSE event and extracts delta text content.
    ///
    /// - Parameter event: A normalized SSE event string.
    /// - Returns: The text delta for `content_block_delta` events, or `nil` for non-content events.
    /// - Throws: `QueryError` for an Anthropic stream error or a token limit.
    static func parseEvent(_ event: String) throws -> String? {
        let eventPrefix = "event:"
        let dataPrefix = "data:"

        var eventType: String?
        var jsonDataString: String?

        for line in event.split(separator: "\n") {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.starts(with: eventPrefix) {
                eventType = trimmedLine
                    .dropFirst(eventPrefix.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if trimmedLine.starts(with: dataPrefix) {
                jsonDataString = trimmedLine
                    .dropFirst(dataPrefix.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if eventType == "error",
           let dataString = jsonDataString,
           let data = dataString.data(using: .utf8),
           let streamError = decodePayload(ClaudeStreamError.self, from: data) {
            throw QueryError(type: .api, errorDataMessage: streamError.error.message)
        }

        guard eventType == "content_block_delta" || eventType == "message_delta",
              let dataString = jsonDataString,
              let data = dataString.data(using: .utf8)
        else {
            return nil
        }

        guard let streamDelta = decodePayload(ClaudeStreamDelta.self, from: data) else {
            logError("Failed to decode Claude SSE data (\(data.count) bytes)")
            return nil
        }

        if eventType == "message_delta" {
            if streamDelta.delta?.stopReason == "max_tokens" {
                throw QueryError(type: .outputLimitExceeded)
            }
            return nil
        }
        return streamDelta.delta?.text
    }

    // MARK: Private

    /// Decodes a Claude SSE payload into the requested model type.
    ///
    /// - Parameters:
    ///   - type: The target model type to decode.
    ///   - data: The raw event payload bytes.
    /// - Returns: The decoded payload, or `nil` if decoding fails.
    private static func decodePayload<Payload: Decodable>(
        _ type: Payload.Type,
        from data: Data
    )
        -> Payload? {
        try? JSONDecoder().decode(type, from: data)
    }
}
