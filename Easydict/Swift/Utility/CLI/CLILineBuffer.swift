//
//  CLILineBuffer.swift
//  Easydict
//

import Foundation

// MARK: - CLILineBuffer

/// Splits raw stdout byte chunks on `0x0A` while preserving multi-byte UTF-8 sequences across reads.
struct CLILineBuffer: Sendable {
    // MARK: Internal

    /// Appends `data` and returns all complete non-empty UTF-8 lines terminated by `\n`.
    mutating func append(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)

        var lines: [String] = []
        var readHead = buffer.startIndex
        while let newlineIndex = buffer[readHead...].firstIndex(of: 0x0A) {
            let lineData = buffer[readHead ..< newlineIndex]
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                lines.append(line)
            }
            readHead = buffer.index(after: newlineIndex)
        }

        buffer = readHead < buffer.endIndex ? Data(buffer[readHead...]) : Data()
        return lines
    }

    /// Decodes and clears any trailing bytes remaining at EOF when stdout lacks a final newline.
    mutating func flushRemainder() -> String? {
        guard !buffer.isEmpty else { return nil }
        defer { buffer = Data() }
        guard let line = String(data: buffer, encoding: .utf8), !line.isEmpty else {
            return nil
        }
        return line
    }

    // MARK: Private

    private var buffer = Data()
}
