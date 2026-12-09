//
//  CLIShellEnvironment.swift
//  Easydict
//

import Foundation

// MARK: - CLIShellEnvironment

/// Loads, parses, caches, and merges allowlisted environment variables from the user's login shell.
///
/// macOS GUI launches from Finder or Dock do not inherit variables exported in `~/.zshrc` or
/// `~/.bashrc`. Framing `printenv` output with sentinels recovers those variables safely even when
/// profile scripts print banners to stdout.
final class CLIShellEnvironment: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        allowedKeys: [String],
        beginSentinel: String,
        endSentinel: String,
        runLoginShell: @escaping @Sendable (String, String) -> String? = { command, shellPath in
            CLIEnvironment.runViaLoginShell(command, shellPath: shellPath)
        }
    ) {
        self.allowedKeys = allowedKeys
        self.allowedKeySet = Set(allowedKeys)
        self.beginSentinel = beginSentinel
        self.endSentinel = endSentinel
        self.runLoginShell = runLoginShell
    }

    // MARK: Internal

    /// Builds the shell script that sources rc files and prints NUL-delimited `KEY=value` pairs.
    func command(shellPath: String) -> String {
        let rcSource = CLIEnvironment.loginShellRCSource(shellPath: shellPath)
        return #"""
        \#(rcSource)
        printf '%s\n' '\#(beginSentinel)'
        /usr/bin/env -0
        printf '\n%s\n' '\#(endSentinel)'
        """#
    }

    /// Extracts allowlisted `KEY=value` pairs framed by sentinels, returning `nil` if either sentinel is absent.
    func extract(from output: String) -> [String: String]? {
        guard let beginRange = output.range(of: beginSentinel),
              let endRange = output.range(
                  of: endSentinel,
                  range: beginRange.upperBound ..< output.endIndex
              )
        else {
            return nil
        }

        var environment: [String: String] = [:]
        let framedOutput = output[beginRange.upperBound ..< endRange.lowerBound]
            .trimmingCharacters(in: .newlines)
        for entry in framedOutput.split(separator: "\0") {
            guard let separatorIndex = entry.firstIndex(of: "=") else {
                continue
            }

            let key = String(entry[..<separatorIndex])
            guard allowedKeySet.contains(key) else { continue }

            let valueStart = entry.index(after: separatorIndex)
            environment[key] = String(entry[valueStart...])
        }
        return environment
    }

    /// Returns cached allowlisted variables from the user's login shell, probing once per instance.
    func load() -> [String: String]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cachedEnvironment {
            return cachedEnvironment
        }

        let shellPath = CLIEnvironment.resolveLoginShellPath(
            environmentShell: ProcessInfo.processInfo.environment["SHELL"]
        )
        let script = command(shellPath: shellPath)
        if let output = runLoginShell(script, shellPath),
           let environment = extract(from: output) {
            cachedEnvironment = environment
            return environment
        }
        return nil
    }

    /// Merges `loginShell` into `inherited`, keeping inherited values (including empty strings)
    /// and deduplicating `PATH` entries in order.
    func merge(
        inherited: [String: String],
        loginShell: [String: String]?
    )
        -> [String: String] {
        var environment = inherited
        let mergedPath = CLIEnvironment.mergePathEntries(environment["PATH"], loginShell?["PATH"])
        if !mergedPath.isEmpty {
            environment["PATH"] = mergedPath
        }

        for key in allowedKeys where key != "PATH" {
            guard environment[key] == nil,
                  let value = loginShell?[key],
                  !value.isEmpty
            else {
                continue
            }
            environment[key] = value
        }

        return environment
    }

    // MARK: Private

    private let allowedKeys: [String]
    private let allowedKeySet: Set<String>
    private let beginSentinel: String
    private let endSentinel: String
    private let runLoginShell: @Sendable (String, String) -> String?
    private let cacheLock = NSLock()
    private var cachedEnvironment: [String: String]?
}
