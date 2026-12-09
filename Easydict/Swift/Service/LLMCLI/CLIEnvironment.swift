//
//  CLIEnvironment.swift
//  Easydict
//

import Foundation

// MARK: - CLIEnvironment

/// Shared environment and login-shell helpers for local CLI integrations.
enum CLIEnvironment {
    /// Merges colon-separated paths in order, dropping duplicate and empty entries.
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

    /// Resolves which shell executable should run login-shell detection.
    ///
    /// Accepts the user's configured shell when it is an absolute executable path,
    /// and otherwise falls back to `/bin/zsh`.
    static func resolveLoginShellPath(environmentShell: String?) -> String {
        guard let environmentShell,
              environmentShell.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: environmentShell)
        else {
            return "/bin/zsh"
        }
        return environmentShell
    }

    /// Returns the shell snippet that sources the runtime rc file for zsh or bash.
    static func loginShellRCSource(shellPath: String) -> String {
        switch URL(fileURLWithPath: shellPath).lastPathComponent {
        case "zsh":
            return #"if [ -r "$HOME/.zshrc" ]; then . "$HOME/.zshrc" >/dev/null 2>/dev/null; fi"#
        case "bash":
            return #"if [ -r "$HOME/.bashrc" ]; then . "$HOME/.bashrc" >/dev/null 2>/dev/null; fi"#
        default:
            return ""
        }
    }

    /// Runs a command via the user's login shell, returning trimmed UTF-8 stdout or `nil` on failure.
    static func runViaLoginShell(_ command: String, shellPath: String? = nil) -> String? {
        guard let outputData = runViaLoginShellData(command, shellPath: shellPath),
              let path = String(data: outputData, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return path.isEmpty ? nil : path
    }

    /// Runs a command via the user's login shell, returning raw stdout bytes or `nil` on failure.
    ///
    /// Uses `-l` so the shell sources the user's profile and picks up their full PATH.
    /// Redirects stderr to `/dev/null` and drains stdout concurrently to avoid 64 KB pipe deadlocks.
    static func runViaLoginShellData(_ command: String, shellPath: String? = nil) -> Data? {
        let shell = shellPath ?? resolveLoginShellPath(
            environmentShell: ProcessInfo.processInfo.environment["SHELL"]
        )
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", command]
        process.standardOutput = pipe
        let devNullHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        process.standardError = devNullHandle ?? Pipe()
        do {
            try process.run()
            var outputData = Data()
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outputData = pipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            process.waitUntilExit()
            try? devNullHandle?.close()
            readGroup.wait()
            guard process.terminationStatus == 0 else { return nil }
            return outputData.isEmpty ? nil : outputData
        } catch {
            try? devNullHandle?.close()
            return nil
        }
    }
}

// MARK: - CLIShellEnvironment

/// Loads, parses, caches, and merges allowlisted environment variables from the user's login shell.
///
/// macOS GUI launches from Finder or Dock do not inherit variables exported in `~/.zshrc` or
/// `~/.bashrc`. Framing `/usr/bin/env -0` output with sentinels recovers those variables safely
/// even when profile scripts print banners to stdout.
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

// MARK: - CLIExecutableLocator

/// Locates and caches a local CLI executable via the user's login shell and fallback paths.
///
/// The cached path is revalidated on each lookup so an uninstall or upgrade is detected
/// automatically, while holding a lock during slow-path discovery prevents concurrent
/// first-time callers from spawning redundant login shells.
final class CLIExecutableLocator: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        binaryName: String,
        fallbackPaths: [String],
        runLoginShell: @escaping @Sendable (String) -> String? = { CLIEnvironment.runViaLoginShell($0) },
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.binaryName = binaryName
        self.fallbackPaths = fallbackPaths
        self.runLoginShell = runLoginShell
        self.isExecutable = isExecutable
    }

    // MARK: Internal

    /// Returns the detected executable path, or `nil` if the binary cannot be found.
    func detectPath() -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = cachedPath {
            if isExecutable(cached) {
                return cached
            }
            cachedPath = nil
        }

        var resolvedPath: String?

        // Login shell scripts can emit banners before `which` output, so inspect each line
        // and accept only the first executable matching the expected basename.
        if let raw = runLoginShell("which \(binaryName)") {
            resolvedPath = raw
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first {
                    !$0.isEmpty
                        && URL(fileURLWithPath: $0).lastPathComponent == binaryName
                        && isExecutable($0)
                }
        }

        if resolvedPath == nil {
            for candidate in fallbackPaths where isExecutable(candidate) {
                resolvedPath = candidate
                break
            }
        }

        if let path = resolvedPath {
            cachedPath = path
            return path
        }
        return nil
    }

    // MARK: Private

    private let binaryName: String
    private let fallbackPaths: [String]
    private let runLoginShell: @Sendable (String) -> String?
    private let isExecutable: @Sendable (String) -> Bool
    private let cacheLock = NSLock()
    private var cachedPath: String?
}
