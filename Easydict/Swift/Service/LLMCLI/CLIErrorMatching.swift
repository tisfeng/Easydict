//
//  CLIErrorMatching.swift
//  Easydict
//

import Foundation

// MARK: - CLIErrorMatching

/// Shared stderr normalization helpers for local CLI error parsing.
enum CLIErrorMatching {
    /// Removes noisy macOS runtime lines from stderr and trims surrounding whitespace.
    static func cleanedStderr(_ stderr: String, ignoringSubstrings: [String] = []) -> String {
        let ignored = ["MallocStackLogging"] + ignoringSubstrings
        return stderr
            .components(separatedBy: "\n")
            .filter { line in
                !ignored.contains { line.contains($0) }
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
