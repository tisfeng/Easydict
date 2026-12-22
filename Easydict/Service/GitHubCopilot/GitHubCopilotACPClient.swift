//
//  GitHubCopilotACPClient.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - GitHubCopilotUsage

/// Usage metrics reported by a Copilot ACP turn.
struct GitHubCopilotUsage {
    let sessionDurationMs: Int
    let inputTokens: Int?
    let outputTokens: Int?
}

// MARK: - GitHubCopilotACPParser

/// Copilot-specific ACP notification and completion parser (requires `messageId` on text chunks).
enum GitHubCopilotACPParser {
    typealias SessionUpdate = CLIACPParser.SessionUpdate

    static func parseNotification(method: String, params: [String: Any]) -> SessionUpdate {
        CLIACPParser.parseNotification(method: method, params: params, requireMessageID: true)
    }

    static func validatePromptCompletion(stopReason: String?, didYieldText: Bool) -> Error? {
        CLIACPParser.validatePromptCompletion(
            stopReason: stopReason,
            didYieldText: didYieldText,
            serviceName: "GitHub Copilot",
            makeError: { GitHubCopilotError.cliError(message: $0) }
        )
    }
}

// MARK: - GitHubCopilotACPClient

/// Discovery, auth isolation, and ACP transport wrapper for `copilot --acp --stdio`.
final class GitHubCopilotACPClient: @unchecked Sendable {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    struct Sandbox {
        let base: CLIACPSandbox

        var root: URL { base.root }
        var homeDirectory: URL { base.directories["home"] ?? base.root }
        var workingDirectory: URL { base.workingDirectory }
        var logDirectory: URL { base.directories["logs"] ?? base.root }
    }

    struct CLICapabilities: Equatable, Sendable {
        let isolationArguments: [String]
        let supportsACP: Bool
    }

    struct TranslationRequest {
        let prompt: String
        let model: String
        let effort: String?
        let binaryPath: String
        let environment: [String: String]
        let isolationArguments: [String]
    }

    static let shared = GitHubCopilotACPClient()
    static let disabledToolsSentinel = "__easydict_tools_disabled__"

    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Merges inherited env with allowlisted login-shell auth/proxy vars, stripping `COPILOT_ALLOW_ALL`.
    static func resolveEnvironment() -> [String: String] {
        var environment = CLIEnvironment.merge(
            inherited: ProcessInfo.processInfo.environment,
            allowedKeys: shellKeys
        )
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    /// Resolves the Copilot CLI effective default model using `COPILOT_MODEL` > `$COPILOT_HOME/settings.json`.
    static func configuredDefaultModel(environment: [String: String]) -> String? {
        if let envModel = environment["COPILOT_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envModel.isEmpty {
            return envModel
        }
        let source = copilotHomeURL(environment: environment).appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: source) else { return nil }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let trimmed = (try? decoder.decode(ModelPreference.self, from: data))?.model?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Probes and single-flights CLI isolation flags and ACP support per binary revision.
    static func capabilities(binary: String, environment: [String: String]) throws -> CLICapabilities {
        let executable = URL(fileURLWithPath: binary).resolvingSymlinksInPath()
        let metadata = try? executable.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])

        capabilitiesLock.lock()
        defer { capabilitiesLock.unlock() }
        if let modified = metadata?.contentModificationDate,
           let size = metadata?.fileSize,
           let cached = cachedCapabilities,
           cached.executable == executable, cached.modified == modified, cached.size == size {
            return cached.capabilities
        }

        let (exitCode, output) = try CLIJSONLProcess.runCapture(timeout: 10) { probe in
            probe.executableURL = URL(fileURLWithPath: binary)
            probe.arguments = ["--no-auto-update", "--help"]
            probe.currentDirectoryURL = FileManager.default.temporaryDirectory
            probe.environment = environment
        }
        guard exitCode == 0 else {
            throw classifyError(message: CLIEnvironment.cleanedStderr(output))
        }
        let parsed = capabilities(help: output)
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize {
            cachedCapabilities = (executable, modified, size, parsed)
        }
        return parsed
    }

    static func capabilities(help: String) -> CLICapabilities {
        let options = help.split(whereSeparator: \.isNewline).compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
        }
        var arguments = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        if options.contains("--no-remote") { arguments.append("--no-remote") }
        arguments.append(options.contains("--sync-session") ? "--sync-session=off" : "--no-remote-export")
        return CLICapabilities(isolationArguments: arguments, supportsACP: options.contains("--acp"))
    }

    static func makeSandboxDirectory() throws -> Sandbox {
        try Sandbox(base: CLIACPSandbox.make(prefix: "easydict-copilot", subdirectories: ["home", "logs"]))
    }

    static func removeSandbox(_ sandbox: Sandbox) {
        sandbox.base.remove()
    }

    static func prepareAuthentication(in directory: URL, environment: [String: String]) throws {
        guard let data = try encodedAuthenticationData(environment: environment) else { return }
        let destination = directory.appendingPathComponent("config.json")
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    static func classifyError(message: String) -> GitHubCopilotError {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .cliError(message: I18nHelper.localizedString("service.github_copilot.cli_error.unknown"))
        }
        let lower = trimmed.lowercased()
        if lower.contains("not logged in") || lower.contains("not authenticated") || lower.contains("no authentication")
            || lower.contains("please login") || lower.contains("please log in") || lower.contains("please sign-in")
            || lower.contains("please sign in") || lower.contains("please run /login") || lower.contains("unauthorized")
            || lower.contains("not licensed") {
            return .notLoggedIn
        }
        if lower.contains("rate limit") || lower.contains("quota") || lower.contains("usage limit")
            || lower.contains("out of requests") {
            return .quotaExceeded(message: trimmed)
        }
        let invalidOption = lower.contains("invalid value")
            && (lower.contains("for '--model") || lower.contains("for '--reasoning-effort"))
        let invalidACP = lower.contains("invalid modelid") || lower.contains("does not support reasoning_effort")
        if invalidOption || invalidACP || lower.contains("unknown model:")
            || lower.contains("unsupported reasoning effort")
            || lower
            .range(of: #"model "[^"]+" (?:from --model flag )?is not available"#, options: .regularExpression) !=
            nil {
            return .modelUnavailable(message: trimmed)
        }
        return .cliError(message: trimmed)
    }

    func sessionDefault(binaryPath: String, environment: [String: String], isolationArguments: [String]) async throws
        -> String? {
        let launch = makeLaunchConfig(
            binaryPath: binaryPath,
            environment: environment,
            isolationArguments: isolationArguments
        )
        return try await client.withSession(launch: launch) { context in
            Self.optionValues(from: context.initialConfigOptions)["model"]
        }
    }

    func translate(
        _ request: TranslationRequest,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage {
        let launch = makeLaunchConfig(
            binaryPath: request.binaryPath,
            environment: request.environment,
            isolationArguments: request.isolationArguments
        )

        let usage = try await client.translate(
            launch: launch,
            prompt: request.prompt,
            debugCommand: "\(request.binaryPath) --acp --stdio",
            debugLogDirectory: { AppPathManager.current.githubCopilotLogDirectory },
            configureSession: { context in
                var options = context.initialConfigOptions.map { Self.optionValues(from: $0) }
                func applyOption(configID: String, value: String, force: Bool = false) async throws {
                    if let options {
                        guard let current = options[configID] else {
                            throw GitHubCopilotError.cliError(message: "ACP session does not advertise \(configID)")
                        }
                        if current == value, !force { return }
                    }
                    let response = try await context.sendRequest(
                        "session/set_config_option",
                        ["sessionId": context.sessionID, "configId": configID, "value": value]
                    )
                    if let updated = response["configOptions"] {
                        options = Self.optionValues(from: updated)
                    }
                }
                // Copilot 1.0.126 advertises effort before its default model is bound.
                // Reassert the live session model before changing effort, without saving a preference.
                let model = request.model.isEmpty ? (options?["model"] ?? "") : request.model
                let changingEffort = request.effort.map { !$0.isEmpty && $0 != options?["reasoning_effort"] } ?? false
                if !model.isEmpty, !request.model.isEmpty || changingEffort {
                    try await applyOption(configID: "model", value: model, force: changingEffort)
                }
                if let effort = request.effort, !effort.isEmpty {
                    try await applyOption(configID: "reasoning_effort", value: effort)
                }
            },
            onDelta: onDelta
        )
        return GitHubCopilotUsage(
            sessionDurationMs: usage.sessionDurationMs,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens
        )
    }

    func configure(enabled: Bool, revision: Int) async {
        let timeout = TimeInterval(Defaults[.copilotIdleLifetime].rawValue)
        guard await client.configure(enabled: enabled, timeout: timeout, revision: revision) else { return }
        guard let binary = Self.detectBinaryPath() else { return }
        let environment = Self.resolveEnvironment()
        guard let options = try? Self.capabilities(binary: binary, environment: environment),
              options.supportsACP else { return }
        await client.warm(makeLaunchConfig(
            binaryPath: binary,
            environment: environment,
            isolationArguments: options.isolationArguments
        ))
    }

    func shutdown() async {
        await client.shutdown()
    }

    func shutdownSync() {
        client.shutdownSync()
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
        "PATH", "COPILOT_HOME", "COPILOT_MODEL", "COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
        "COPILOT_GH_HOST", "GH_HOST", "GH_CONFIG_DIR", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]
    private static let locator = CLIExecutableLocator(
        binaryName: "copilot",
        fallbackPaths: [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            "\(NSHomeDirectory())/.local/bin/copilot",
        ]
    )
    private static let capabilitiesLock = NSLock()
    private nonisolated(unsafe) static var cachedCapabilities: (
        executable: URL, modified: Date, size: Int, capabilities: CLICapabilities
    )?
    private static let authLock = NSLock()
    private nonisolated(unsafe) static var cachedAuth: (
        path: String, modified: Date, size: Int, data: Data?
    )?

    private let client = CLIACPClient(policy: .init(
        queueLabel: "com.easydict.copilot-acp-io",
        serviceName: "GitHub Copilot",
        requireMessageID: true,
        strictProtocolVersion1: false,
        respondToServerRequest: { _, _ in .error(code: -32601, message: "Tool permissions are disabled") },
        mapRemoteError: { _, message in classifyError(message: message) },
        mapTerminationError: { message in classifyError(message: message) },
        makeUnexpectedToolUseError: { GitHubCopilotError.unexpectedToolUse },
        makeCLIError: { GitHubCopilotError.cliError(message: $0) }
    ))

    private static func copilotHomeURL(environment: [String: String]) -> URL {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        return URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath, isDirectory: true)
    }

    private static func encodedAuthenticationData(environment: [String: String]) throws -> Data? {
        let source = copilotHomeURL(environment: environment).appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        let meta = try? source.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])

        if let modified = meta?.contentModificationDate, let size = meta?.fileSize {
            if let hit = authLock.withLock({ cachedAuth }),
               hit.path == source.path, hit.modified == modified, hit.size == size {
                return hit.data
            }
        }

        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let state = try decoder.decode(AccountState.self, from: Data(contentsOf: source))
        let encoded = (state.lastLoggedInUser != nil || state.loggedInUsers?.isEmpty == false)
            ? try JSONEncoder().encode(state)
            : nil
        if let modified = meta?.contentModificationDate, let size = meta?.fileSize {
            authLock.withLock { cachedAuth = (source.path, modified, size, encoded) }
        }
        return encoded
    }

    private static func optionValues(from rawOptions: Any?) -> [String: String] {
        guard let list = rawOptions as? [[String: Any]] else { return [:] }
        var values: [String: String] = [:]
        for item in list {
            if let id = item["id"] as? String {
                values[id] = (item["currentValue"] as? String) ?? ""
            }
        }
        return values
    }

    private func makeLaunchConfig(
        binaryPath: String,
        environment: [String: String],
        isolationArguments: [String]
    )
        -> CLIACPClient.LaunchConfig {
        let authData = try? Self.encodedAuthenticationData(environment: environment)
        let fingerprint = CLIACPClient.LaunchFingerprint.make(
            binaryPath: binaryPath,
            environment: environment,
            allowedKeys: Self.shellKeys,
            extraKey: isolationArguments,
            authData: authData
        )
        return CLIACPClient.LaunchConfig(
            fingerprint: fingerprint,
            makeSandbox: { try CLIACPSandbox.make(prefix: "easydict-copilot", subdirectories: ["home", "logs"]) },
            prepareSandbox: { sandbox in
                guard let authData, let home = sandbox.directories["home"] else { return }
                let destination = home.appendingPathComponent("config.json")
                try authData.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            },
            configureProcess: { child, sandbox in
                var processEnv = environment
                processEnv["COPILOT_HOME"] = (sandbox.directories["home"] ?? sandbox.root).path
                let logDir = (sandbox.directories["logs"] ?? sandbox.root).path
                child.executableURL = URL(fileURLWithPath: fingerprint.binaryPath)
                child.arguments = [
                    "--acp", "--stdio", "--no-ask-user", "--log-dir", logDir,
                ] + fingerprint.extraKey + [
                    "--available-tools", Self.disabledToolsSentinel,
                ]
                child.environment = processEnv
                child.currentDirectoryURL = sandbox.workingDirectory
            }
        )
    }
}
