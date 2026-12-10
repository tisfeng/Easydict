//
//  GitHubCopilotACPClient.swift
//  Easydict
//

import Foundation

// MARK: - GitHubCopilotACPFallbackError

/// Signals an ACP transport/protocol failure before any text was yielded,
/// allowing callers to fall back cleanly to one-shot `copilot -p`.
struct GitHubCopilotACPFallbackError: Error, LocalizedError {
    let underlying: Error

    var errorDescription: String? {
        underlying.localizedDescription
    }
}

// MARK: - GitHubCopilotRequestParameters

/// Resolved execution inputs shared by ACP and one-shot `copilot -p` execution paths.
struct GitHubCopilotRequestParameters: Sendable {
    let prompt: String
    let model: String
    let effort: String?
    let binaryPath: String
    let environment: [String: String]
    let isolationArguments: [String]
}

// MARK: - GitHubCopilotACPParser

/// Pure ACP notification/completion parser for `copilot --acp --stdio`.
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
        else {
            return .ignored
        }

        switch kind {
        case "agent_message_chunk":
            // Copilot CLI emits diagnostic `Info:`/`Warning:` notices as `agent_message_chunk`
            // without `messageId` during `session/prompt`; require `messageId` so only real model
            // output streams through (if a future CLI omits it on real replies, `didYieldText == false`
            // safely triggers `GitHubCopilotACPFallbackError` to one-shot `copilot -p`).
            guard let messageID = update["messageId"] as? String, !messageID.isEmpty,
                  let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text" || content["type"] == nil,
                  let text = content["text"] as? String, !text.isEmpty
            else {
                return .ignored
            }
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
            guard didYieldText else {
                return GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP turn produced no text")
                )
            }
            return nil
        }
        return GitHubCopilotError.cliError(message: "GitHub Copilot stopped early: \(stopReason ?? "unknown")")
    }
}

// MARK: - GitHubCopilotACPClient

/// Owns an on-demand, long-lived `copilot --acp --stdio` daemon with isolated per-query ACP sessions.
actor GitHubCopilotACPClient {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    static let shared = GitHubCopilotACPClient()

    /// Runs one isolated translation prompt over a pooled `copilot --acp --stdio` session.
    func run(
        _ params: GitHubCopilotRequestParameters,
        logger: CLIRunLogger?,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let authData = try GitHubCopilotRunner.encodedAuthenticationData(environment: params.environment)
        let fingerprint = ACPLaunchFingerprint.make(params: params, authData: authData)

        idleTask?.cancel()
        idleTask = nil

        logger?.start()
        let startedAt = ProcessInfo.processInfo.systemUptime
        var activeDaemon: DaemonState?
        var createdSessionID: String?
        var activeState: ActiveSession?
        var didFinishLogger = false

        func finishLogger(stderr: String, exitCode: Int) {
            guard !didFinishLogger else { return }
            didFinishLogger = true
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            logger?.finish(stderr: stderr, exitCode: exitCode, duration: elapsed)
        }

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
            finishLogger(stderr: "ACP request aborted", exitCode: 1)
            scheduleIdleShutdown()
        }

        do {
            let daemon = try await ensureDaemon(
                fingerprint: fingerprint,
                authData: authData,
                environment: params.environment
            )
            activeDaemon = daemon
            try Task.checkCancellation()

            let (sessionID, configOptionIDs) = try await createSession(on: daemon)
            createdSessionID = sessionID

            let state = ActiveSession(onDelta: onDelta, logger: logger)
            daemon.activeSessions[sessionID] = state
            activeState = state
            try Task.checkCancellation()

            try await configureSession(
                sessionID,
                configOptionIDs: configOptionIDs,
                on: daemon,
                model: params.model,
                effort: params.effort
            )
            try Task.checkCancellation()

            let promptResult = try await executePrompt(params.prompt, sessionID: sessionID, on: daemon, state: state)
            let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
            let promptUsage = promptResult["usage"] as? [String: Any]
            finishLogger(stderr: "", exitCode: 0)
            return GitHubCopilotUsage(
                sessionDurationMs: elapsedMs,
                inputTokens: promptUsage?["inputTokens"] as? Int,
                outputTokens: promptUsage?["outputTokens"] as? Int
            )
        } catch let error as GitHubCopilotError {
            if case .notLoggedIn = error, let activeDaemon {
                closeDaemon(activeDaemon, error: error)
            }
            finishLogger(stderr: error.localizedDescription, exitCode: 1)
            throw error
        } catch {
            finishLogger(stderr: error.localizedDescription, exitCode: 1)
            throw error
        }
    }

    /// Terminates any running daemon and removes its sandbox directory.
    func shutdown() async {
        startupTask?.task.cancel()
        startupTask = nil
        guard let daemon else { return }
        closeDaemon(daemon, error: CancellationError())
    }

    /// Synchronous process and sandbox cleanup called during `NSApplication.willTerminate`.
    nonisolated func shutdownSync() {
        connection.terminateSynchronously()
    }

    // MARK: Private

    private struct ACPLaunchFingerprint: Equatable {
        let binaryPath: String
        let modified: Date?
        let size: Int?
        let isolationArguments: [String]
        let authData: Data?
        let environment: [String: String]

        static func make(params: GitHubCopilotRequestParameters, authData: Data?) -> ACPLaunchFingerprint {
            let resolved = URL(fileURLWithPath: params.binaryPath).resolvingSymlinksInPath()
            let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return ACPLaunchFingerprint(
                binaryPath: resolved.path,
                modified: meta?.contentModificationDate,
                size: meta?.fileSize,
                isolationArguments: params.isolationArguments,
                authData: authData,
                environment: GitHubCopilotRunner.fingerprintEnvironment(params.environment)
            )
        }
    }

    private final class ActiveSession {
        // MARK: Lifecycle

        init(onDelta: @escaping @Sendable (String) -> (), logger: CLIRunLogger?) {
            self.onDelta = onDelta
            self.logger = logger
        }

        // MARK: Internal

        let onDelta: @Sendable (String) -> ()
        let logger: CLIRunLogger?
        var promptRequestID: Int?
        var cancelFallbackTask: Task<(), Never>?
        var isPromptActive = false
        var didYieldText = false
        var unexpectedToolUse = false
    }

    private final class DaemonState {
        // MARK: Lifecycle

        init(sessionID: UUID, fingerprint: ACPLaunchFingerprint, sandbox: GitHubCopilotRunner.Sandbox) {
            self.sessionID = sessionID
            self.fingerprint = fingerprint
            self.sandbox = sandbox
        }

        // MARK: Internal

        let sessionID: UUID
        let fingerprint: ACPLaunchFingerprint
        let sandbox: GitHubCopilotRunner.Sandbox
        var initialized = false
        var supportsSessionClose = true
        var retired = false
        var inFlightReservations = 0
        var activeSessions: [String: ActiveSession] = [:]
    }

    private static let idleTimeout: TimeInterval = 300
    private static let requestTimeout: TimeInterval = 20
    private static let promptTimeout: TimeInterval = 120

    private let connection = CLIJSONRPCConnection(
        queueLabel: "com.easydict.copilot-acp-io",
        includeJSONRPCVersion: true,
        writingOptions: []
    )
    private var daemon: DaemonState?
    private var startupTask: (id: UUID, fingerprint: ACPLaunchFingerprint, task: Task<DaemonState, Error>)?
    private var idleTask: Task<(), Never>?
}

// MARK: - ACP RPC Helpers

extension GitHubCopilotACPClient {
    private func ensureDaemon(
        fingerprint: ACPLaunchFingerprint,
        authData: Data?,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        while true {
            if let startup = startupTask {
                guard startup.fingerprint == fingerprint else {
                    throw GitHubCopilotACPFallbackError(
                        underlying: GitHubCopilotError.cliError(message: "ACP daemon is starting with different config")
                    )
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
                        throw GitHubCopilotACPFallbackError(
                            underlying: GitHubCopilotError.cliError(message: "Active ACP daemon uses different config")
                        )
                    }
                    closeDaemon(existing, error: CancellationError())
                } else if existing.retired {
                    throw GitHubCopilotACPFallbackError(
                        underlying: GitHubCopilotError.cliError(message: "ACP daemon is retiring")
                    )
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
                if self.startupTask?.id == startupID {
                    self.startupTask = nil
                }
            }
            let sandbox = try GitHubCopilotRunner.makeSandboxDirectory()
            var launchedDaemon: DaemonState?
            do {
                try writeAuthConfig(authData, to: sandbox)
                let newDaemon = try await launchDaemon(
                    fingerprint: fingerprint,
                    sandbox: sandbox,
                    environment: environment
                )
                launchedDaemon = newDaemon
                return try await initializeDaemon(newDaemon)
            } catch is CancellationError {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: CancellationError())
                } else {
                    GitHubCopilotRunner.removeSandbox(sandbox)
                }
                throw CancellationError()
            } catch let error as GitHubCopilotError {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: error)
                } else {
                    GitHubCopilotRunner.removeSandbox(sandbox)
                }
                if case .notLoggedIn = error { throw error }
                if case .quotaExceeded = error { throw error }
                throw GitHubCopilotACPFallbackError(underlying: error)
            } catch let error as GitHubCopilotACPFallbackError {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: error)
                } else {
                    GitHubCopilotRunner.removeSandbox(sandbox)
                }
                throw error
            } catch {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: error)
                } else {
                    GitHubCopilotRunner.removeSandbox(sandbox)
                }
                throw GitHubCopilotACPFallbackError(underlying: error)
            }
        }
        startupTask = (startupID, fingerprint, task)
        let ready = try await task.value
        try Task.checkCancellation()
        guard !ready.retired, daemon === ready else {
            return try await ensureDaemon(fingerprint: fingerprint, authData: authData, environment: environment)
        }
        ready.inFlightReservations += 1
        return ready
    }

    private func writeAuthConfig(_ authData: Data?, to sandbox: GitHubCopilotRunner.Sandbox) throws {
        guard let authData else { return }
        do {
            let destination = sandbox.homeDirectory.appendingPathComponent("config.json")
            try authData.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            GitHubCopilotRunner.removeSandbox(sandbox)
            throw error
        }
    }

    private func launchDaemon(
        fingerprint: ACPLaunchFingerprint,
        sandbox: GitHubCopilotRunner.Sandbox,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        let processEnv = GitHubCopilotRunner.buildProcessEnvironment(
            homeDirectoryPath: sandbox.homeDirectory.path,
            inheritedEnvironment: environment
        )
        let arguments = [
            "--acp", "--stdio", "--no-ask-user",
            "--log-dir", sandbox.logDirectory.path,
        ] + fingerprint.isolationArguments + [
            "--available-tools", GitHubCopilotRunner.disabledToolsSentinel,
        ]

        do {
            let sessionID = try await connection.connect(
                configure: { child in
                    child.executableURL = URL(fileURLWithPath: fingerprint.binaryPath)
                    child.arguments = arguments
                    child.environment = processEnv
                    child.currentDirectoryURL = sandbox.workingDirectory
                },
                onSyncTerminate: {
                    GitHubCopilotRunner.removeSandbox(sandbox)
                },
                mapTerminationError: { stderr in
                    let stderrText = String(data: stderr, encoding: .utf8) ?? ""
                    let error = parseGitHubCopilotError(fromStdout: "", stderr: stderrText)
                    switch error {
                    case .modelUnavailable, .notLoggedIn, .quotaExceeded:
                        return error
                    default:
                        return GitHubCopilotACPFallbackError(underlying: error)
                    }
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
        } catch {
            GitHubCopilotRunner.removeSandbox(sandbox)
            throw error
        }
    }

    private func initializeDaemon(_ target: DaemonState) async throws -> DaemonState {
        do {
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
                throw GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP initialize missing protocolVersion")
                )
            }
            let sessionCapabilities = (initResult["agentCapabilities"] as? [String: Any])?[
                "sessionCapabilities"
            ] as? [String: Any]
            target.supportsSessionClose = sessionCapabilities?["close"] != nil
            target.initialized = true
            return target
        } catch {
            closeDaemon(target, error: error)
            throw error
        }
    }

    private func createSession(on target: DaemonState) async throws
        -> (sessionID: String, configOptionIDs: Set<String>?) {
        do {
            let result = try await sendMappedRequest(
                sessionID: target.sessionID,
                method: "session/new",
                params: [
                    "cwd": target.sandbox.workingDirectory.path,
                    "mcpServers": [] as [Any],
                ],
                timeout: Self.requestTimeout
            )
            guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
                throw GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP session/new missing sessionId")
                )
            }
            let configOptionIDs: Set<String>? = (result["configOptions"] as? [[String: Any]]).map { options in
                Set(options.compactMap { $0["id"] as? String })
            }
            return (sessionID, configOptionIDs)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GitHubCopilotACPFallbackError {
            throw error
        } catch let error as GitHubCopilotError {
            if case .notLoggedIn = error { throw error }
            if case .quotaExceeded = error { throw error }
            throw GitHubCopilotACPFallbackError(underlying: error)
        } catch {
            throw GitHubCopilotACPFallbackError(underlying: error)
        }
    }

    private func configureSession(
        _ acpSessionID: String,
        configOptionIDs: Set<String>?,
        on target: DaemonState,
        model: String,
        effort: String?
    ) async throws {
        var currentOptionIDs = configOptionIDs

        @discardableResult
        func applyOption(configID: String, value: String) async throws -> [String: Any] {
            if let currentOptionIDs, !currentOptionIDs.contains(configID) {
                throw GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP session does not advertise \(configID)")
                )
            }
            do {
                return try await sendMappedRequest(
                    sessionID: target.sessionID,
                    method: "session/set_config_option",
                    params: ["sessionId": acpSessionID, "configId": configID, "value": value],
                    timeout: Self.requestTimeout,
                    mapRemoteError: { _, message in
                        let classified = classifyGitHubCopilotError(message: message)
                        switch classified {
                        case .modelUnavailable, .notLoggedIn, .quotaExceeded:
                            return classified
                        default:
                            return GitHubCopilotACPFallbackError(underlying: classified)
                        }
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GitHubCopilotACPFallbackError {
                throw error
            } catch let error as GitHubCopilotError {
                switch error {
                case .modelUnavailable, .notLoggedIn, .quotaExceeded:
                    throw error
                default:
                    throw GitHubCopilotACPFallbackError(underlying: error)
                }
            } catch {
                throw GitHubCopilotACPFallbackError(underlying: error)
            }
        }

        if !model.isEmpty {
            let response = try await applyOption(configID: "model", value: model)
            if let updatedOptions = response["configOptions"] as? [[String: Any]] {
                currentOptionIDs = Set(updatedOptions.compactMap { $0["id"] as? String })
            }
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
                    onRequestID: { state.promptRequestID = $0 },
                    mapRemoteError: { _, message in classifyGitHubCopilotError(message: message) }
                )
            } onCancel: { [weak self] in
                Task { await self?.cancelACPSession(acpSessionID, daemonSessionID: target.sessionID) }
            }
        } catch {
            if state.unexpectedToolUse {
                throw GitHubCopilotError.unexpectedToolUse
            }
            if error is URLError {
                await cancelACPSession(acpSessionID, daemonSessionID: target.sessionID)
            }
            if let copilotError = error as? GitHubCopilotError {
                throw copilotError
            }
            if let fallback = error as? GitHubCopilotACPFallbackError {
                throw state.didYieldText ? fallback.underlying : fallback
            }
            if !state.didYieldText, !(error is CancellationError) {
                throw GitHubCopilotACPFallbackError(underlying: error)
            }
            throw error
        }

        if state.unexpectedToolUse {
            throw GitHubCopilotError.unexpectedToolUse
        }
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
        onRequestID: ((Int) -> ())? = nil,
        mapRemoteError: @Sendable (Int?, String) -> Error = { _, message in
            GitHubCopilotError.cliError(message: message)
        }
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
        } catch let CLIJSONRPCError.remoteError(code, message) {
            throw mapRemoteError(code, message.isEmpty ? "ACP request failed" : message)
        } catch CLIJSONRPCError.timeout {
            throw URLError(.timedOut)
        } catch CLIJSONRPCError.notConnected {
            throw GitHubCopilotACPFallbackError(
                underlying: GitHubCopilotError.cliError(message: "ACP daemon is not running")
            )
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
                guard let active = daemon.activeSessions[acpSessionID],
                      active.isPromptActive
                else { return }
                active.didYieldText = true
                active.logger?.appendStdout(delta)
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
        let stderrText = String(data: stderr, encoding: .utf8) ?? ""
        let error = parseGitHubCopilotError(fromStdout: "", stderr: stderrText)
        closeDaemon(daemon, error: GitHubCopilotACPFallbackError(underlying: error), terminate: false)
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

        Task { [connection, sandbox = target.sandbox] in
            await connection.close(sessionID: target.sessionID, error: error, terminate: terminate)
            GitHubCopilotRunner.removeSandbox(sandbox)
        }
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
