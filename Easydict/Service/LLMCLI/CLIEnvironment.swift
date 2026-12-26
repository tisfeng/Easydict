//
//  CLIEnvironment.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/04.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIEnvironment

/// Shared login-shell environment snapshot and stderr helpers for local CLI services.
enum CLIEnvironment {
    // MARK: Internal

    static let beginMarker = "__EZ_CLI_ENV_BEGIN__"
    static let endMarker = "__EZ_CLI_ENV_END__"

    /// Merges colon-separated PATH entries in order, dropping duplicate and empty items.
    static func mergePathEntries(_ inherited: String?, _ loginShell: String?) -> String {
        var seen = Set<String>()
        var result: [String] = []
        for source in [inherited, loginShell] {
            guard let source else { continue }
            for entry in source.split(separator: ":") {
                let path = String(entry)
                if seen.insert(path).inserted {
                    result.append(path)
                }
            }
        }
        return result.joined(separator: ":")
    }

    /// Merges `loginShell` values into `inherited` (where `inherited` always wins) for `allowedKeys`.
    static func merge(
        inherited: [String: String],
        loginShell: [String: String]? = sharedLoginShellEnvironment(),
        allowedKeys: [String]
    )
        -> [String: String] {
        var environment = inherited
        let mergedPath = mergePathEntries(environment["PATH"], loginShell?["PATH"])
        if !mergedPath.isEmpty {
            environment["PATH"] = mergedPath
        }
        for key in allowedKeys where key != "PATH" {
            guard environment[key] == nil,
                  let value = loginShell?[key],
                  !value.isEmpty
            else { continue }
            environment[key] = value
        }
        return environment
    }

    /// Extracts NUL-delimited `KEY=value` pairs framed by login-shell sentinels, skipping invalid UTF-8 entries.
    static func extractEnvironment(from data: Data) -> [String: String]? {
        let beginData = Data(beginMarker.utf8)
        let endData = Data(endMarker.utf8)
        guard let beginRange = data.range(of: beginData),
              let endRange = data.range(of: endData, in: beginRange.upperBound ..< data.endIndex)
        else { return nil }

        var result: [String: String] = [:]
        for entry in data[beginRange.upperBound ..< endRange.lowerBound].split(separator: 0x00) {
            guard let eqIndex = entry.firstIndex(of: 0x3D) else { continue }
            var keySlice = entry[..<eqIndex]
            while keySlice.first == 0x0A || keySlice.first == 0x0D {
                keySlice = keySlice.dropFirst()
            }
            guard let key = String(data: keySlice, encoding: .utf8),
                  !key.isEmpty,
                  let value = String(data: entry[entry.index(after: eqIndex)...], encoding: .utf8)
            else { continue }
            result[key] = value
        }
        return result
    }

    /// Returns a cached login-shell environment snapshot, probed at most once with a 5-second cap.
    static func sharedLoginShellEnvironment() -> [String: String]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if didLoadLoginShell {
            return cachedLoginShell
        }
        didLoadLoginShell = true
        let shellPath = resolveLoginShellPath(ProcessInfo.processInfo.environment["SHELL"])
        if let output = runLoginShellCapture(script: shellCaptureScript(shellPath: shellPath), shellPath: shellPath) {
            cachedLoginShell = extractEnvironment(from: output)
        }
        return cachedLoginShell
    }

    /// Strips noisy macOS runtime lines from stderr and trims surrounding whitespace.
    static func cleanedStderr(_ stderr: String, ignoringSubstrings: [String] = []) -> String {
        let ignored = ["MallocStackLogging"] + ignoringSubstrings
        return stderr
            .components(separatedBy: "\n")
            .filter { line in !ignored.contains { line.contains($0) } }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Private

    private static let cacheLock = NSLock()
    private static var didLoadLoginShell = false
    private static var cachedLoginShell: [String: String]?

    private static func resolveLoginShellPath(_ configured: String?) -> String {
        guard let configured,
              configured.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: configured)
        else { return "/bin/zsh" }
        return configured
    }

    private static func shellCaptureScript(shellPath: String) -> String {
        let rcSource = switch URL(fileURLWithPath: shellPath).lastPathComponent {
        case "zsh":
            #"if [ -r "$HOME/.zshrc" ]; then . "$HOME/.zshrc" >/dev/null 2>/dev/null; fi"#
        case "bash":
            #"if [ -r "$HOME/.bashrc" ]; then . "$HOME/.bashrc" >/dev/null 2>/dev/null; fi"#
        default:
            ""
        }
        return """
        \(rcSource)
        printf '%s\\n' '\(beginMarker)'
        /usr/bin/env -0
        printf '\\n%s\\n' '\(endMarker)'
        """
    }

    private static func runLoginShellCapture(script: String, shellPath: String) -> Data? {
        guard let result = try? CLIJSONLProcess.runCaptureData(timeout: 5, combineStderr: false, configure: { process in
                  process.executableURL = URL(fileURLWithPath: shellPath)
                  process.arguments = ["-l", "-c", script]
              }),
              result.exitCode == 0,
              !result.data.isEmpty
        else { return nil }
        return result.data
    }
}

// MARK: - CLIExecutableLocator

/// Locates and caches a local CLI executable using the merged login-shell PATH and fallback paths.
final class CLIExecutableLocator: @unchecked Sendable {
    // MARK: Lifecycle

    init(binaryName: String, fallbackPaths: [String]) {
        self.binaryName = binaryName
        self.fallbackPaths = fallbackPaths
    }

    // MARK: Internal

    /// Returns the detected executable path, or `nil` when absent.
    func detectPath() -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        let fileManager = FileManager.default
        if let cached = cachedPath {
            if fileManager.isExecutableFile(atPath: cached) {
                return cached
            }
            cachedPath = nil
        }

        let mergedPath = CLIEnvironment.mergePathEntries(
            ProcessInfo.processInfo.environment["PATH"],
            CLIEnvironment.sharedLoginShellEnvironment()?["PATH"]
        )
        let searchCandidates = mergedPath.split(separator: ":").map {
            URL(fileURLWithPath: String($0), isDirectory: true)
                .appendingPathComponent(binaryName)
                .path
        } + fallbackPaths

        for candidate in searchCandidates where fileManager.isExecutableFile(atPath: candidate) {
            cachedPath = candidate
            return candidate
        }
        return nil
    }

    // MARK: Private

    private let binaryName: String
    private let fallbackPaths: [String]
    private let cacheLock = NSLock()
    private var cachedPath: String?
}

// MARK: - CLIACPSandbox

/// Isolated temporary directory tree owned by one ACP daemon lifetime.
struct CLIACPSandbox: Sendable {
    let root: URL
    let workingDirectory: URL
    let directories: [String: URL]

    static func make(prefix: String, subdirectories: [String] = []) throws -> CLIACPSandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let working = root.appendingPathComponent("work", isDirectory: true)
        var extra: [String: URL] = [:]
        var toCreate = [root, working]
        for name in subdirectories {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            extra[name] = dir
            toCreate.append(dir)
        }
        do {
            for directory in toCreate {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        return CLIACPSandbox(root: root, workingDirectory: working, directories: extra)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
