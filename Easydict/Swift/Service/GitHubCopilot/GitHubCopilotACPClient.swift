//
//  GitHubCopilotACPClient.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - GitHubCopilotUsage

/// Usage metrics reported by a Copilot ACP turn.
struct GitHubCopilotUsage {
    let sessionDurationMs: Int
    let inputTokens: Int?
    let outputTokens: Int?
}

// MARK: - GitHubCopilotACPParser

/// Pure ACP notification and completion parser for `copilot --acp --stdio`.
enum GitHubCopilotACPParser {
    enum SessionUpdate: Equatable {
        case textDelta(sessionID: String, delta: String)
        case unexpectedToolUse(sessionID: String)
        case ignored
    }

    static func parseNotification(method: String, params: [String: Any]) -> SessionUpdate {
        guard method == "session/update",
              let sessionID = params["sessionId"] as? String, !sessionID.isEmpty,
              let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String
        else { return .ignored }

        switch kind {
        case "agent_message_chunk":
            // Require non-empty `messageId` so diagnostic Info/Warning notices do not stream as translation text.
            guard let messageID = update["messageId"] as? String, !messageID.isEmpty,
                  let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text" || content["type"] == nil,
                  let text = content["text"] as? String, !text.isEmpty
            else { return .ignored }
            return .textDelta(sessionID: sessionID, delta: text)

        case "tool_call", "tool_call_update":
            return .unexpectedToolUse(sessionID: sessionID)

        default:
            return .ignored
        }
    }

    static func validatePromptCompletion(stopReason: String?, didYieldText: Bool) -> Error? {
        if stopReason == "cancelled" {
            return CancellationError()
        }
        if stopReason == nil || stopReason == "end_turn" {
            return didYieldText ? nil : GitHubCopilotError.cliError(message: "ACP turn produced no text")
        }
        return GitHubCopilotError.cliError(message: "GitHub Copilot stopped early: \(stopReason ?? "unknown")")
    }
}

// MARK: - GitHubCopilotACPClient

/// Owns a long-lived `copilot --acp --stdio` daemon with isolated per-query ACP sessions.
actor GitHubCopilotACPClient {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    struct Sandbox {
        let root: URL
        let homeDirectory: URL
        let workingDirectory: URL
        let logDirectory: URL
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

    nonisolated static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Merges inherited env with allowlisted login-shell auth/proxy vars, stripping `COPILOT_ALLOW_ALL`.
    nonisolated static func resolveEnvironment() -> [String: String] {
        var environment = CLIEnvironment.merge(
            inherited: ProcessInfo.processInfo.environment,
            allowedKeys: shellKeys
        )
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    /// Resolves the Copilot CLI effective default model using `COPILOT_MODEL` > `$COPILOT_HOME/settings.json`.
    nonisolated static func configuredDefaultModel(environment: [String: String]) -> String? {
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
    nonisolated static func capabilities(binary: String, environment: [String: String]) throws -> CLICapabilities {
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

    nonisolated static func capabilities(help: String) -> CLICapabilities {
        let options = help.split(whereSeparator: \.isNewline).compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
        }
        var arguments = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        if options.contains("--no-remote") { arguments.append("--no-remote") }
        arguments.append(options.contains("--sync-session") ? "--sync-session=off" : "--no-remote-export")
        return CLICapabilities(isolationArguments: arguments, supportsACP: options.contains("--acp"))
    }

    nonisolated static func makeSandboxDirectory() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-copilot-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let working = root.appendingPathComponent("work", isDirectory: true)
        let logs = root.appendingPathComponent("logs", isDirectory: true)
        do {
            for directory in [root, home, working, logs] {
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
        return Sandbox(root: root, homeDirectory: home, workingDirectory: working, logDirectory: logs)
    }

    nonisolated static func removeSandbox(_ sandbox: Sandbox) {
        try? FileManager.default.removeItem(at: sandbox.root)
    }

    nonisolated static func prepareAuthentication(in directory: URL, environment: [String: String]) throws {
        guard let data = try encodedAuthenticationData(environment: environment) else { return }
        let destination = directory.appendingPathComponent("config.json")
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    nonisolated static func classifyError(message: String) -> GitHubCopilotError {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .cliError(message: String(localized: "service.github_copilot.cli_error.unknown"))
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

    func translate(
        _ request: TranslationRequest,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage {
        let fingerprint = LaunchFingerprint.make(
            binaryPath: request.binaryPath,
            isolationArguments: request.isolationArguments,
            environment: request.environment
        )

        idleTask?.cancel()
        idleTask = nil
        let startedAt = ProcessInfo.processInfo.systemUptime
        var activeDaemon: DaemonState?
        var createdSessionID: String?
        var activeState: ActiveSession?

        #if AGENT_CLI_DEBUG
        let debugLogger = CLIDebugFileLogger(
            logDirectory: { AppPathManager.current.githubCopilotLogDirectory },
            command: "\(request.binaryPath) --acp --stdio",
            prompt: request.prompt
        )
        #endif

        defer {
            activeState?.cancelFallbackTask?.cancel()
            if let daemon = activeDaemon {
                daemon.inFlightReservations = max(0, daemon.inFlightReservations - 1)
                if let sessionID = createdSessionID {
                    daemon.activeSessions.removeValue(forKey: sessionID)
                    if daemon.supportsSessionClose {
                        Task { [connection] in
                            try? await connection.sendUnawaitedRequest(
                                sessionID: daemon.sessionID,
                                method: "session/close",
                                params: ["sessionId": sessionID]
                            )
                        }
                    } else {
                        daemon.retired = true
                    }
                }
                if daemon.retired, daemon.activeSessions.isEmpty, daemon.inFlightReservations == 0 {
                    closeDaemon(daemon, error: CancellationError())
                }
            }
            scheduleIdleShutdown()
        }

        let daemon = try await ensureDaemon(fingerprint: fingerprint, environment: request.environment)
        activeDaemon = daemon
        try Task.checkCancellation()

        let (sessionID, configOptions) = try await createSession(on: daemon)
        createdSessionID = sessionID

        let state = ActiveSession(onDelta: onDelta)
        daemon.activeSessions[sessionID] = state
        activeState = state
        try Task.checkCancellation()

        try await configureSession(
            sessionID,
            initialOptions: configOptions,
            on: daemon,
            model: request.model,
            effort: request.effort
        )
        try Task.checkCancellation()

        let promptResult = try await executePrompt(request.prompt, sessionID: sessionID, on: daemon, state: state)
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        let promptUsage = promptResult["usage"] as? [String: Any]
        let usage = GitHubCopilotUsage(
            sessionDurationMs: elapsedMs,
            inputTokens: promptUsage?["inputTokens"] as? Int,
            outputTokens: promptUsage?["outputTokens"] as? Int
        )
        #if AGENT_CLI_DEBUG
        let tokenPart = if let inputTokens = usage.inputTokens, let outputTokens = usage.outputTokens {
            "tokens in=\(inputTokens) out=\(outputTokens) · "
        } else {
            ""
        }
        debugLogger.writeCompletion(
            stderr: "",
            exitCode: 0,
            duration: Double(elapsedMs) / 1000.0,
            usage: "\(tokenPart)session \(elapsedMs)ms"
        )
        #endif
        return usage
    }

    func shutdown() async {
        startupTask?.task.cancel()
        startupTask = nil
        guard let daemon else { return }
        closeDaemon(daemon, error: CancellationError())
    }

    nonisolated func shutdownSync() {
        connection.terminateSynchronously()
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

    private struct LaunchFingerprint: Equatable {
        let binaryPath: String
        let modified: Date?
        let size: Int?
        let isolationArguments: [String]
        let authData: Data?
        let environment: [String: String]

        static func make(
            binaryPath: String,
            isolationArguments: [String],
            environment: [String: String]
        )
            -> LaunchFingerprint {
            let resolved = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath()
            let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let authData = try? encodedAuthenticationData(environment: environment)
            var filteredEnv: [String: String] = [:]
            for key in shellKeys {
                if let value = environment[key] { filteredEnv[key] = value }
            }
            return LaunchFingerprint(
                binaryPath: resolved.path,
                modified: meta?.contentModificationDate,
                size: meta?.fileSize,
                isolationArguments: isolationArguments,
                authData: authData,
                environment: filteredEnv
            )
        }
    }

    private final class ActiveSession {
        // MARK: Lifecycle

        init(onDelta: @escaping @Sendable (String) -> ()) {
            self.onDelta = onDelta
        }

        // MARK: Internal

        let onDelta: @Sendable (String) -> ()
        var promptRequestID: Int?
        var cancelFallbackTask: Task<(), Never>?
        var isPromptActive = false
        var didYieldText = false
        var unexpectedToolUse = false
    }

    private final class DaemonState {
        // MARK: Lifecycle

        init(sessionID: UUID, fingerprint: LaunchFingerprint, sandbox: Sandbox) {
            self.sessionID = sessionID
            self.fingerprint = fingerprint
            self.sandbox = sandbox
        }

        // MARK: Internal

        let sessionID: UUID
        let fingerprint: LaunchFingerprint
        let sandbox: Sandbox
        var initialized = false
        var supportsSessionClose = true
        var retired = false
        var inFlightReservations = 0
        var activeSessions: [String: ActiveSession] = [:]
    }

    private static let idleTimeout: TimeInterval = 1800
    private static let requestTimeout: TimeInterval = 20
    private static let promptTimeout: TimeInterval = 120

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

    private let connection = CLIJSONRPCConnection(
        queueLabel: "com.easydict.copilot-acp-io",
        includeJSONRPCVersion: true
    )
    private var daemon: DaemonState?
    private var startupTask: (id: UUID, fingerprint: LaunchFingerprint, task: Task<DaemonState, Error>)?
    private var idleTask: Task<(), Never>?
    private var closeWaiters: [UUID: [UUID: CheckedContinuation<(), Error>]] = [:]

    private nonisolated static func copilotHomeURL(environment: [String: String]) -> URL {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        return URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath, isDirectory: true)
    }

    private nonisolated static func encodedAuthenticationData(environment: [String: String]) throws -> Data? {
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
}

// MARK: - ACP Session & RPC

extension GitHubCopilotACPClient {
    private func ensureDaemon(
        fingerprint: LaunchFingerprint,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        while true {
            if let startup = startupTask {
                guard startup.fingerprint == fingerprint else {
                    throw GitHubCopilotError.cliError(message: "ACP daemon is starting with different config")
                }
                let ready = try await startup.task.value
                try Task.checkCancellation()
                guard !ready.retired, daemon === ready else { continue }
                ready.inFlightReservations += 1
                return ready
            }

            if let existing = daemon {
                if existing.fingerprint != fingerprint {
                    guard existing.activeSessions.isEmpty, existing.inFlightReservations == 0 else {
                        throw GitHubCopilotError.cliError(message: "Active ACP daemon uses different config")
                    }
                    closeDaemon(existing, error: CancellationError())
                } else if existing.retired {
                    try await waitForDaemonClose(sessionID: existing.sessionID)
                    try Task.checkCancellation()
                    continue
                } else if existing.initialized {
                    existing.inFlightReservations += 1
                    return existing
                } else {
                    closeDaemon(existing, error: CancellationError())
                }
            }
            break
        }

        let startupID = UUID()
        let task = Task<DaemonState, Error> {
            defer {
                if self.startupTask?.id == startupID { self.startupTask = nil }
            }
            let sandbox = try Self.makeSandboxDirectory()
            var launchedDaemon: DaemonState?
            do {
                if let authData = fingerprint.authData {
                    let destination = sandbox.homeDirectory.appendingPathComponent("config.json")
                    try authData.write(to: destination, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                }
                let newDaemon = try await launchDaemon(
                    fingerprint: fingerprint,
                    sandbox: sandbox,
                    environment: environment
                )
                launchedDaemon = newDaemon
                return try await initializeDaemon(newDaemon)
            } catch {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: error)
                } else {
                    Self.removeSandbox(sandbox)
                }
                throw error
            }
        }
        startupTask = (startupID, fingerprint, task)
        let ready = try await task.value
        try Task.checkCancellation()
        guard !ready.retired, daemon === ready else {
            return try await ensureDaemon(fingerprint: fingerprint, environment: environment)
        }
        ready.inFlightReservations += 1
        return ready
    }

    private func launchDaemon(
        fingerprint: LaunchFingerprint,
        sandbox: Sandbox,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        var processEnv = environment
        processEnv["COPILOT_HOME"] = sandbox.homeDirectory.path
        let arguments = [
            "--acp", "--stdio", "--no-ask-user",
            "--log-dir", sandbox.logDirectory.path,
        ] + fingerprint.isolationArguments + [
            "--available-tools", Self.disabledToolsSentinel,
        ]

        let sessionID = try await connection.connect(
            configure: { child in
                child.executableURL = URL(fileURLWithPath: fingerprint.binaryPath)
                child.arguments = arguments
                child.environment = processEnv
                child.currentDirectoryURL = sandbox.workingDirectory
            },
            onSyncTerminate: { Self.removeSandbox(sandbox) },
            mapTerminationError: { stderr in
                Self.classifyError(message: CLIEnvironment.cleanedStderr(String(data: stderr, encoding: .utf8) ?? ""))
            },
            onMessage: { [weak self] sessionID, message in
                await self?.handleRPCMessage(message, sessionID: sessionID)
            },
            onTerminated: { [weak self] sessionID, stderr in
                await self?.handleTermination(sessionID: sessionID, stderr: stderr)
            }
        )
        let state = DaemonState(sessionID: sessionID, fingerprint: fingerprint, sandbox: sandbox)
        daemon = state
        return state
    }

    private func initializeDaemon(_ target: DaemonState) async throws -> DaemonState {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let initResult = try await sendMappedRequest(
            sessionID: target.sessionID,
            method: "initialize",
            params: [
                "protocolVersion": 1,
                "clientCapabilities": [String: Any](),
                "clientInfo": ["name": "easydict", "version": version],
            ],
            timeout: Self.requestTimeout
        )
        guard daemon === target else { throw CancellationError() }
        guard initResult["protocolVersion"] != nil else {
            throw GitHubCopilotError.cliError(message: "ACP initialize missing protocolVersion")
        }
        let sessionCapabilities = (initResult["agentCapabilities"] as? [String: Any])?[
            "sessionCapabilities"
        ] as? [String: Any]
        target.supportsSessionClose = sessionCapabilities?["close"] != nil
        target.initialized = true
        return target
    }

    private func createSession(on target: DaemonState) async throws
        -> (sessionID: String, configOptions: [String: String]?) {
        let result = try await sendMappedRequest(
            sessionID: target.sessionID,
            method: "session/new",
            params: [
                "cwd": target.sandbox.workingDirectory.path,
                "mcpServers": [] as [Any],
            ],
            timeout: Self.requestTimeout,
            closeOnTimeout: false
        )
        guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
            throw GitHubCopilotError.cliError(message: "ACP session/new missing sessionId")
        }
        let options = result["configOptions"].map { Self.optionValues(from: $0) }
        return (sessionID, options)
    }

    private func configureSession(
        _ acpSessionID: String,
        initialOptions: [String: String]?,
        on target: DaemonState,
        model: String,
        effort: String?
    ) async throws {
        var options = initialOptions

        func applyOption(configID: String, value: String) async throws {
            if let options {
                guard let current = options[configID] else {
                    throw GitHubCopilotError.cliError(message: "ACP session does not advertise \(configID)")
                }
                if current == value { return }
            }
            let response = try await sendMappedRequest(
                sessionID: target.sessionID,
                method: "session/set_config_option",
                params: ["sessionId": acpSessionID, "configId": configID, "value": value],
                timeout: Self.requestTimeout,
                closeOnTimeout: false
            )
            if let updated = response["configOptions"] {
                options = Self.optionValues(from: updated)
            }
        }

        if !model.isEmpty {
            try await applyOption(configID: "model", value: model)
        }
        if let effort, !effort.isEmpty {
            try await applyOption(configID: "reasoning_effort", value: effort)
        }
    }

    private func executePrompt(
        _ prompt: String,
        sessionID acpSessionID: String,
        on target: DaemonState,
        state: ActiveSession
    ) async throws
        -> [String: Any] {
        state.isPromptActive = true
        defer { state.isPromptActive = false }

        let promptResult: [String: Any]
        do {
            promptResult = try await withTaskCancellationHandler {
                try await sendMappedRequest(
                    sessionID: target.sessionID,
                    method: "session/prompt",
                    params: [
                        "sessionId": acpSessionID,
                        "prompt": [["type": "text", "text": prompt]],
                    ],
                    timeout: Self.promptTimeout,
                    closeOnTimeout: false,
                    onRequestID: { state.promptRequestID = $0 }
                )
            } onCancel: { [weak self] in
                Task { await self?.cancelACPSession(acpSessionID, daemonSessionID: target.sessionID) }
            }
        } catch {
            if state.unexpectedToolUse { throw GitHubCopilotError.unexpectedToolUse }
            if error is URLError {
                await cancelACPSession(acpSessionID, daemonSessionID: target.sessionID)
            }
            throw error
        }

        if state.unexpectedToolUse { throw GitHubCopilotError.unexpectedToolUse }
        if let completionError = GitHubCopilotACPParser.validatePromptCompletion(
            stopReason: promptResult["stopReason"] as? String,
            didYieldText: state.didYieldText
        ) {
            throw completionError
        }
        return promptResult
    }

    private func sendMappedRequest(
        sessionID: UUID,
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        closeOnTimeout: Bool = true,
        onRequestID: ((Int) -> ())? = nil
    ) async throws
        -> [String: Any] {
        do {
            return try await connection.sendRequest(
                sessionID: sessionID,
                method: method,
                params: params,
                timeout: timeout,
                closeOnTimeout: closeOnTimeout,
                onRequestID: onRequestID
            )
        } catch let CLIJSONRPCError.remoteError(_, message) {
            throw Self.classifyError(message: message.isEmpty ? "ACP request failed" : message)
        } catch CLIJSONRPCError.timeout {
            throw URLError(.timedOut)
        } catch CLIJSONRPCError.notConnected {
            throw GitHubCopilotError.cliError(message: "ACP daemon is not running")
        }
    }

    private func cancelACPSession(_ acpSessionID: String, daemonSessionID: UUID) async {
        guard let daemon, daemon.sessionID == daemonSessionID else { return }
        try? await connection.sendNotification(
            sessionID: daemonSessionID,
            method: "session/cancel",
            params: ["sessionId": acpSessionID]
        )
        guard let active = daemon.activeSessions[acpSessionID],
              let requestID = active.promptRequestID,
              active.cancelFallbackTask == nil
        else { return }
        active.cancelFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.connection.cancelRequest(requestID)
        }
    }

    private func handleRPCMessage(_ message: CLIJSONRPCMessage, sessionID: UUID) async {
        guard let daemon, daemon.sessionID == sessionID else { return }
        switch message {
        case let .serverRequest(id, _, params):
            try? await connection.sendErrorResponse(
                sessionID: sessionID,
                id: id,
                code: -32601,
                message: "Tool permissions are disabled"
            )
            if let acpSessionID = params["sessionId"] as? String,
               let active = daemon.activeSessions[acpSessionID] {
                active.unexpectedToolUse = true
                await cancelACPSession(acpSessionID, daemonSessionID: sessionID)
            }

        case let .notification(method, params):
            switch GitHubCopilotACPParser.parseNotification(method: method, params: params) {
            case let .textDelta(acpSessionID, delta):
                guard let active = daemon.activeSessions[acpSessionID], active.isPromptActive else { return }
                active.didYieldText = true
                active.onDelta(delta)
            case let .unexpectedToolUse(acpSessionID):
                guard let active = daemon.activeSessions[acpSessionID] else { return }
                active.unexpectedToolUse = true
                await cancelACPSession(acpSessionID, daemonSessionID: sessionID)
            case .ignored:
                break
            }

        case .malformed:
            break
        }
    }

    private func handleTermination(sessionID: UUID, stderr: Data) {
        guard let daemon, daemon.sessionID == sessionID else { return }
        let message = CLIEnvironment.cleanedStderr(String(data: stderr, encoding: .utf8) ?? "")
        closeDaemon(daemon, error: Self.classifyError(message: message), terminate: false)
    }

    private func closeDaemon(_ target: DaemonState, error: Error, terminate: Bool = true) {
        if daemon === target {
            daemon = nil
            idleTask?.cancel()
            idleTask = nil
        }
        for active in target.activeSessions.values {
            active.cancelFallbackTask?.cancel()
        }
        target.activeSessions.removeAll()
        if let waiters = closeWaiters.removeValue(forKey: target.sessionID) {
            for continuation in waiters.values { continuation.resume() }
        }
        Task { [connection, sandbox = target.sandbox] in
            await connection.close(sessionID: target.sessionID, error: error, terminate: terminate)
            Self.removeSandbox(sandbox)
        }
    }

    private func waitForDaemonClose(sessionID: UUID) async throws {
        guard daemon?.sessionID == sessionID else { return }
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard daemon?.sessionID == sessionID else { return continuation.resume() }
                if Task.isCancelled { return continuation.resume(throwing: CancellationError()) }
                closeWaiters[sessionID, default: [:]][waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelCloseWaiter(waiterID, sessionID: sessionID) }
        }
    }

    private func cancelCloseWaiter(_ waiterID: UUID, sessionID: UUID) {
        guard var waiters = closeWaiters[sessionID],
              let continuation = waiters.removeValue(forKey: waiterID)
        else { return }
        closeWaiters[sessionID] = waiters.isEmpty ? nil : waiters
        continuation.resume(throwing: CancellationError())
    }

    private func scheduleIdleShutdown() {
        guard let daemon, daemon.activeSessions.isEmpty, daemon.inFlightReservations == 0 else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleTimeout))
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() {
        guard let daemon, daemon.activeSessions.isEmpty, daemon.inFlightReservations == 0 else { return }
        closeDaemon(daemon, error: CancellationError())
    }
}
