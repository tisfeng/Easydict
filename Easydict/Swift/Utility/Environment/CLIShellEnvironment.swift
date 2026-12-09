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
        runLoginShellData: @escaping @Sendable (String, String) -> Data? = { command, shellPath in
            CLIEnvironment.runViaLoginShellData(command, shellPath: shellPath)
        }
    ) {
        self.allowedKeys = allowedKeys
        self.allowedKeySet = Set(allowedKeys)
        self.beginSentinel = beginSentinel
        self.endSentinel = endSentinel
        self.runLoginShellData = runLoginShellData
    }

    convenience init(
        allowedKeys: [String],
        beginSentinel: String,
        endSentinel: String,
        runLoginShell: @escaping @Sendable (String, String) -> String?
    ) {
        self.init(
            allowedKeys: allowedKeys,
            beginSentinel: beginSentinel,
            endSentinel: endSentinel,
            runLoginShellData: { command, shellPath in
                runLoginShell(command, shellPath).map { Data($0.utf8) }
            }
        )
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
        extract(fromData: Data(output.utf8))
    }

    /// Extracts allowlisted `KEY=value` pairs from raw bytes, ignoring invalid UTF-8 in unallowlisted entries.
    func extract(fromData data: Data) -> [String: String]? {
        let beginData = Data(beginSentinel.utf8)
        let endData = Data(endSentinel.utf8)
        guard let beginRange = data.range(of: beginData),
              let endRange = data.range(of: endData, in: beginRange.upperBound ..< data.endIndex)
        else {
            return nil
        }

        var framed = Data(data[beginRange.upperBound ..< endRange.lowerBound])
        while framed.first == 0x0A || framed.first == 0x0D {
            framed.removeFirst()
        }
        while framed.last == 0x0A || framed.last == 0x0D {
            framed.removeLast()
        }

        var environment: [String: String] = [:]
        for entry in framed.split(separator: 0x00) {
            guard let eqIndex = entry.firstIndex(of: 0x3D),
                  let key = String(data: entry[..<eqIndex], encoding: .utf8),
                  allowedKeySet.contains(key),
                  let value = String(data: entry[entry.index(after: eqIndex)...], encoding: .utf8)
            else {
                continue
            }
            environment[key] = value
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
        if let output = runLoginShellData(script, shellPath),
           let environment = extract(fromData: output) {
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
    private let runLoginShellData: @Sendable (String, String) -> Data?
    private let cacheLock = NSLock()
    private var cachedEnvironment: [String: String]?
}
