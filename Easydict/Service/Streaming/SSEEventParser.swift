//
//  SSEEventParser.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Frames complete SSE events. Providers interpret their own data and completion markers.
struct SSEEventParser {
    // MARK: Internal

    static func consume(
        _ bytes: URLSession.AsyncBytes, deliverPendingEvent: Bool = false, onEvent: (String) throws -> ()
    ) async throws {
        var parser = SSEEventParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let frame = parser.append(byte), let event = String(data: frame, encoding: .utf8) {
                try onEvent(event)
            }
        }
        // Some providers send the stop reason without a trailing blank line.
        if deliverPendingEvent, let frame = parser.takePendingEvent(),
           let event = String(data: frame, encoding: .utf8) {
            try Task.checkCancellation()
            try onEvent(event)
        }
    }

    /// CR, LF and CRLF each end one line, even across transport reads.
    mutating func append(_ byte: UInt8) -> Data? {
        let followsCR = previousWasCR
        previousWasCR = byte == 0x0D
        if byte == 0x0A, followsCR { return nil }
        guard previousWasCR || byte == 0x0A else {
            buffer.append(byte)
            return nil
        }
        guard !buffer.isEmpty else { return nil }
        if buffer.last == 0x0A {
            buffer.removeLast()
            return takePendingEvent()
        }
        buffer.append(0x0A)
        return nil
    }

    /// OpenAI-compatible endpoints may close without a final blank line.
    mutating func takePendingEvent() -> Data? {
        guard !buffer.isEmpty else { return nil }
        defer { buffer = Data() }
        return buffer
    }

    // MARK: Private

    private var previousWasCR = false
    private var buffer = Data()
}
