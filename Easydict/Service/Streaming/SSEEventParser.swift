//
//  SSEEventParser.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Frames complete SSE events. Providers interpret their own data and completion markers.
struct SSEEventParser {
    // MARK: Internal

    static func consume(_ bytes: URLSession.AsyncBytes, onEvent: (String) -> ()) async throws {
        var parser = SSEEventParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = parser.append(byte) { onEvent(event) }
        }
    }

    /// Decode only at blank lines so a byte boundary cannot split a UTF-8 scalar.
    mutating func append(_ byte: UInt8) -> String? {
        guard byte == 0x0A else {
            buffer.append(byte)
            return nil
        }
        if buffer.last == 0x0D { buffer.removeLast() }
        guard !buffer.isEmpty else { return nil }
        guard buffer.last == 0x0A else {
            buffer.append(0x0A)
            return nil
        }
        buffer.removeLast()
        defer { buffer.removeAll(keepingCapacity: true) }
        return String(bytes: buffer, encoding: .utf8)
    }

    // MARK: Private

    private var buffer: [UInt8] = []
}
