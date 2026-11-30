//
//  GitHubCopilotEnvironment.swift
//  Easydict
//
//  Created by tisfeng on 2026/09/26.
//

import Darwin
import Foundation

/// Restores the CLI launch context that Finder and Xcode do not inherit from the user's shell.
enum GitHubCopilotEnvironment {
    // MARK: Internal

    /// Parent values win; the login shell fills only authentication and network configuration.
    /// PATH is merged so CLI dependencies, including the `gh` authentication fallback, are found.
    static func resolve() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let shellEnvironment = loginShellEnvironment()
        var paths: [String] = []
        for path in [environment["PATH"], shellEnvironment?["PATH"]].compactMap({ $0 }) {
            for entry in path.split(separator: ":").map(String.init) where !paths.contains(entry) {
                paths.append(entry)
            }
        }
        if !paths.isEmpty {
            environment["PATH"] = paths.joined(separator: ":")
        }
        for key in shellKeys where key != "PATH" && environment[key] == nil {
            if let value = shellEnvironment?[key], !value.isEmpty {
                environment[key] = value
            }
        }
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    /// Inspect the same binary, directory and environment that will run the request. CLI 1.0.103
    /// retired the remote-control switch; history sync has its own independently named option.
    static func isolationArguments(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> [String] {
        // CLI help starts the runtime on older installations. Reuse it until the executable changes.
        let executable = URL(fileURLWithPath: binary).resolvingSymlinksInPath()
        let metadata = try? executable.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize,
           let cached = lock.withLock({ cachedIsolation }),
           cached.executable == executable, cached.modified == modified, cached.size == size {
            return cached.arguments
        }

        let help = try readHelp(binary: binary, workingDirectory: workingDirectory, environment: environment)
        let arguments = isolationArguments(help: help)
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize {
            lock.withLock { cachedIsolation = (executable, modified, size, arguments) }
        }
        return arguments
    }

    static func isolationArguments(help: String) -> [String] {
        let options = help.split(whereSeparator: \.isNewline).compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
        }
        var arguments = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        if options.contains("--no-remote") {
            arguments.append("--no-remote")
        }
        arguments.append(options.contains("--sync-session") ? "--sync-session=off" : "--no-remote-export")
        return arguments
    }

    /// Copies only account identifiers into the disposable home. The CLI uses them to look up
    /// its own keychain entries. Decode and encode typed fields so tokens, hooks, plugins, and
    /// trusted directories can never be carried over from the user's application state.
    /// Read on every request so a subsequent `copilot login` or account switch takes effect.
    static func prepareAuthentication(in directory: URL, environment: [String: String]) throws {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        let source = URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath)
            .appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return }

        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let state = try decoder.decode(AccountState.self, from: Data(contentsOf: source))
        guard state.lastLoggedInUser != nil || state.loggedInUsers?.isEmpty == false else { return }

        let destination = directory.appendingPathComponent("config.json")
        try JSONEncoder().encode(state).write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Reads only the saved model preference; hooks, permissions and tools remain isolated.
    /// A session-only `/model` selection is intentionally not imported.
    static func defaultModel(environment: [String: String]) throws -> String {
        let home = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? ((environment["HOME"] ?? NSHomeDirectory()) as NSString).appendingPathComponent(".copilot")
        let source = URL(fileURLWithPath: (home as NSString).expandingTildeInPath)
            .appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return "" }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        return try decoder.decode(ModelPreference.self, from: Data(contentsOf: source))
            .model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: Private

    private struct Account: Codable {
        let host: String
        let login: String
    }

    private struct AccountState: Codable {
        let lastLoggedInUser: Account?
        let loggedInUsers: [Account]?
    }

    private struct ModelPreference: Decodable {
        let model: String?
    }

    private static let shellKeys = [
        "PATH", "COPILOT_HOME", "COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
        "COPILOT_GH_HOST", "GH_HOST", "GH_CONFIG_DIR", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]
    private static let beginMarker = "__EZ_COPILOT_ENV_BEGIN__"
    private static let endMarker = "__EZ_COPILOT_ENV_END__"
    private static let lock = NSLock()
    private static var cachedIsolation: (executable: URL, modified: Date, size: Int, arguments: [String])?
    private static var cachedShellEnvironment: [String: String]?

    /// Some CLI releases keep running after printing help. A file in the disposable sandbox
    /// lets us wait for process termination without blocking on pipe capacity or EOF.
    private static func readHelp(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> String {
        let capture = workingDirectory.deletingLastPathComponent().appendingPathComponent("cli-help.txt")
        try Data().write(to: capture, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: capture) }
        let output = try FileHandle(forWritingTo: capture)
        defer { try? output.close() }

        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: binary)
        probe.arguments = ["--no-auto-update", "--help"]
        probe.currentDirectoryURL = workingDirectory
        probe.environment = environment
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = output
        let exited = DispatchSemaphore(value: 0)
        probe.terminationHandler = { _ in exited.signal() }
        try probe.run()
        guard exited.wait(timeout: .now() + 10) == .success else {
            if probe.isRunning { kill(probe.processIdentifier, SIGKILL) }
            throw URLError(.timedOut)
        }
        let help = try String(contentsOf: capture, encoding: .utf8)
        guard probe.terminationStatus == 0 else {
            throw parseGitHubCopilotError(fromStdout: "", stderr: help)
        }
        return help
    }

    /// Match Codex's shell recovery without importing unrelated Codex credentials.
    /// Shell output is kept in memory and never logged because it may contain tokens.
    private static func loginShellEnvironment() -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedShellEnvironment { return cachedShellEnvironment }

        let shell = GitHubCopilotRunner.resolveLoginShellPath(
            environmentShell: ProcessInfo.processInfo.environment["SHELL"]
        )
        let sourceRC: String
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "zsh":
            sourceRC = #"if [ -r "$HOME/.zshrc" ]; then . "$HOME/.zshrc" >/dev/null 2>/dev/null; fi"#
        case "bash":
            sourceRC = #"if [ -r "$HOME/.bashrc" ]; then . "$HOME/.bashrc" >/dev/null 2>/dev/null; fi"#
        default:
            sourceRC = ""
        }
        let command = #"""
        \#(sourceRC)
        printf '%s\n' '\#(beginMarker)'
        for key in \#(shellKeys.joined(separator: " ")); do
          if value=$(/usr/bin/printenv "$key"); then
            printf '%s=%s\0' "$key" "$value"
          fi
        done
        printf '\n%s\n' '\#(endMarker)'
        """#
        guard let output = GitHubCopilotRunner.runViaLoginShell(command),
              let begin = output.range(of: beginMarker),
              let end = output.range(of: endMarker, range: begin.upperBound ..< output.endIndex)
        else { return nil }

        var environment: [String: String] = [:]
        for rawEntry in output[begin.upperBound ..< end.lowerBound].split(separator: "\0") {
            let entry = rawEntry.trimmingCharacters(in: .newlines)
            guard let separator = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<separator])
            guard shellKeys.contains(key) else { continue }
            environment[key] = String(entry[entry.index(after: separator)...])
        }
        cachedShellEnvironment = environment
        return environment
    }
}
