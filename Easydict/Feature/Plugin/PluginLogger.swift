//
//  PluginLogger.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginLogger

/// Writes redacted per-plugin diagnostic logs to `logs/plugins/<plugin-id>.log`.
/// Never records raw secrets or full query text.
final class PluginLogger: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default,
        maxFileBytes: Int = 1_048_576
    ) {
        self.pathManager = pathManager
        self.fileManager = fileManager
        self.maxFileBytes = maxFileBytes
    }

    // MARK: Internal

    static func redact(message: String, secrets: [String]) -> String {
        var result = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        for secret in secrets where secret.count >= 4 {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
        }

        // Redact common bearer token / API key header fragments if a plugin accidentally logs them.
        if let bearerRegex = try? NSRegularExpression(
            pattern: #"(?i)(Bearer\s+)[A-Za-z0-9._\-+/=]{8,}"#
        ) {
            let range = NSRange(result.startIndex..., in: result)
            result = bearerRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "$1[REDACTED]"
            )
        }

        if result.count > 1024 {
            result = String(result.prefix(1024)) + "...[truncated]"
        }
        return result
    }

    static func isSafePluginID(_ pluginID: String) -> Bool {
        AppPathManager.isSafePluginID(pluginID)
    }

    func log(
        level: String,
        pluginID: String,
        message: String,
        redactedValues: [String] = []
    ) {
        guard Self.isSafePluginID(pluginID) else { return }
        let sanitized = Self.redact(message: message, secrets: redactedValues)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] [\(level.uppercased())] \(sanitized)\n"
        guard let lineData = line.data(using: .utf8) else { return }

        lock.withLock {
            do {
                try pathManager.ensureDirectoryExists(at: pathManager.pluginLogsDirectory)
                let logsDir = pathManager.pluginLogsDirectory.resolvingSymlinksInPath().standardizedFileURL
                let fileURL = pathManager.pluginLogFileURL(for: pluginID).standardizedFileURL
                let logsPrefix = logsDir.path.hasSuffix("/") ? logsDir.path : logsDir.path + "/"
                guard fileURL.path.hasPrefix(logsPrefix) else { return }
                if fileManager.fileExists(atPath: fileURL.path) {
                    let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path)
                    let currentSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                    if currentSize + lineData.count > maxFileBytes {
                        try lineData.write(to: fileURL, options: .atomic)
                        return
                    }
                    let handle = try FileHandle(forWritingTo: fileURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: lineData)
                } else {
                    try lineData.write(to: fileURL, options: .atomic)
                }
            } catch {
                // Logging failures must never interrupt plugin execution.
            }
        }
    }

    func removeLogs(pluginID: String) {
        guard Self.isSafePluginID(pluginID) else { return }
        lock.withLock {
            let fileURL = pathManager.pluginLogFileURL(for: pluginID)
            if fileManager.fileExists(atPath: fileURL.path) {
                try? fileManager.removeItem(at: fileURL)
            }
        }
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let maxFileBytes: Int
    private let lock = NSLock()
}
