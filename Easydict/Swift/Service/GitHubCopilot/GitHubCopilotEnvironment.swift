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

    /// Capabilities probed once per CLI executable binary.
    struct CLICapabilities: Equatable, Sendable {
        let isolationArguments: [String]
        let supportsACP: Bool
    }

    /// Parent values win; the login shell fills only authentication and network configuration.
    /// PATH is merged so CLI dependencies, including the `gh` authentication fallback, are found.
    static func resolve() -> [String: String] {
        var environment = shellEnvironment.merge(
            inherited: ProcessInfo.processInfo.environment,
            loginShell: shellEnvironment.load()
        )
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    /// Probes and caches isolation flags and ACP support for the given binary.
    static func capabilities(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> CLICapabilities {
        // CLI help starts the runtime on older installations. Reuse it until the executable changes.
        let executable = URL(fileURLWithPath: binary).resolvingSymlinksInPath()
        let metadata = try? executable.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize,
           let cached = lock.withLock({ cachedCapabilities }),
           cached.executable == executable, cached.modified == modified, cached.size == size {
            return cached.capabilities
        }

        let help = try readHelp(binary: binary, workingDirectory: workingDirectory, environment: environment)
        let parsed = capabilities(help: help)
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize {
            lock.withLock { cachedCapabilities = (executable, modified, size, parsed) }
        }
        return parsed
    }

    /// Parses isolation arguments and ACP support from `copilot --help` output.
    static func capabilities(help: String) -> CLICapabilities {
        let options = help.split(whereSeparator: \.isNewline).compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
        }
        var arguments = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        if options.contains("--no-remote") {
            arguments.append("--no-remote")
        }
        arguments.append(options.contains("--sync-session") ? "--sync-session=off" : "--no-remote-export")
        return CLICapabilities(isolationArguments: arguments, supportsACP: options.contains("--acp"))
    }

    /// Inspect the same binary, directory and environment that will run the request. CLI 1.0.103
    /// retired the remote-control switch; history sync has its own independently named option.
    static func isolationArguments(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> [String] {
        try capabilities(binary: binary, workingDirectory: workingDirectory, environment: environment)
            .isolationArguments
    }

    static func isolationArguments(help: String) -> [String] {
        capabilities(help: help).isolationArguments
    }

    /// Copies only account identifiers into the disposable home. The CLI uses them to look up
    /// its own keychain entries. Decode and encode typed fields so tokens, hooks, plugins, and
    /// trusted directories can never be carried over from the user's application state.
    /// Read on every request so a subsequent `copilot login` or account switch takes effect.
    static func prepareAuthentication(in directory: URL, environment: [String: String]) throws {
        guard let data = try encodedAuthenticationData(environment: environment) else { return }

        let destination = directory.appendingPathComponent("config.json")
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Reads and encodes only the typed account state from the user's Copilot config file.
    static func encodedAuthenticationData(environment: [String: String]) throws -> Data? {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        let source = URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath)
            .appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }

        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let state = try decoder.decode(AccountState.self, from: Data(contentsOf: source))
        guard state.lastLoggedInUser != nil || state.loggedInUsers?.isEmpty == false else { return nil }
        return try JSONEncoder().encode(state)
    }

    /// Returns the subset of resolved environment keys relevant to CLI launch and auth state.
    static func fingerprintEnvironment(_ environment: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in shellKeys {
            if let value = environment[key] {
                result[key] = value
            }
        }
        return result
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
    private static let shellEnvironment = CLIShellEnvironment(
        allowedKeys: shellKeys,
        beginSentinel: "__EZ_COPILOT_ENV_BEGIN__",
        endSentinel: "__EZ_COPILOT_ENV_END__"
    )
    private static let lock = NSLock()
    private static var cachedCapabilities: (
        executable: URL, modified: Date, size: Int, capabilities: CLICapabilities
    )?

    /// Some CLI releases keep running after printing help. A file in the disposable sandbox
    /// lets us wait for process termination without blocking on pipe capacity or EOF.
    private static func readHelp(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> String {
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-copilot-help-\(UUID().uuidString).txt")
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
}
