//
//  CLIACPClient.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIACPUsage

/// Usage metrics reported by an ACP prompt turn.
struct CLIACPUsage: Sendable {
    let sessionDurationMs: Int
    let inputTokens: Int?
    let outputTokens: Int?
    let thoughtTokens: Int?
    let cachedReadTokens: Int?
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

// MARK: - CLIACPParser

/// Shared ACP notification, protocol-version, and prompt-completion parser.
enum CLIACPParser {
    enum SessionUpdate: Equatable {
        case textDelta(sessionID: String, delta: String)
        case unexpectedToolUse(sessionID: String)
        case ignored
    }

    static func isSupportedProtocolVersion(_ rawValue: Any?) -> Bool {
        guard let number = rawValue as? NSNumber,
              CFBooleanGetTypeID() != CFGetTypeID(number)
        else { return false }
        return number.doubleValue == 1
    }

    static func parseNotification(
        method: String,
        params: [String: Any],
        requireMessageID: Bool
    )
        -> SessionUpdate {
        guard method == "session/update",
              let sessionID = params["sessionId"] as? String, !sessionID.isEmpty,
              let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String
        else { return .ignored }

        switch kind {
        case "agent_message_chunk":
            if requireMessageID {
                guard let messageID = update["messageId"] as? String, !messageID.isEmpty else {
                    return .ignored
                }
            }
            guard let content = update["content"] as? [String: Any],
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

    static func validatePromptCompletion(
        stopReason: String?,
        didYieldText: Bool,
        serviceName: String,
        makeError: (String) -> Error
    )
        -> Error? {
        if stopReason == "cancelled" {
            return CancellationError()
        }
        if stopReason == nil || stopReason == "end_turn" {
            return didYieldText ? nil : makeError("ACP turn produced no text")
        }
        return makeError("\(serviceName) stopped early: \(stopReason ?? "unknown")")
    }
}

// MARK: - CLIACPClient

/// Shared persistent ACP (`--stdio`) daemon manager with isolated per-query sessions.
actor CLIACPClient {
    // MARK: Lifecycle

    init(policy: Policy) {
        self.policy = policy
        self.connection = CLIJSONRPCConnection(
            queueLabel: policy.queueLabel,
            includeJSONRPCVersion: true
        )
    }

    // MARK: Internal

    enum ServerRequestReply {
        case result([String: Any])
        case error(code: Int, message: String)
    }

    struct Policy: Sendable {
        let queueLabel: String
        let serviceName: String
        let requireMessageID: Bool
        let strictProtocolVersion1: Bool
        let respondToServerRequest: @Sendable (String, [String: Any]) -> ServerRequestReply
        let mapRemoteError: @Sendable (Int?, String) -> Error
        let mapTerminationError: @Sendable (String) -> Error
        let makeUnexpectedToolUseError: @Sendable () -> Error
        let makeCLIError: @Sendable (String) -> Error
    }

    struct LaunchFingerprint: Equatable, Sendable {
        let binaryPath: String
        let modified: Date?
        let size: Int?
        let extraKey: [String]
        let authData: Data?
        let environment: [String: String]

        static func make(
            binaryPath: String,
            environment: [String: String],
            allowedKeys: [String],
            extraKey: [String] = [],
            authData: Data? = nil
        )
            -> LaunchFingerprint {
            let resolved = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath()
            let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            var filtered: [String: String] = [:]
            for key in allowedKeys {
                if let value = environment[key] { filtered[key] = value }
            }
            return LaunchFingerprint(
                binaryPath: resolved.path,
                modified: meta?.contentModificationDate,
                size: meta?.fileSize,
                extraKey: extraKey,
                authData: authData,
                environment: filtered
            )
        }
    }

    struct LaunchConfig: Sendable {
        // MARK: Lifecycle

        init(
            fingerprint: LaunchFingerprint,
            makeSandbox: @escaping @Sendable () throws -> CLIACPSandbox,
            prepareSandbox: @escaping @Sendable (CLIACPSandbox) throws -> () = { _ in },
            configureProcess: @escaping @Sendable (Process, CLIACPSandbox) -> (),
            sessionNewMeta: @escaping @Sendable () -> [String: Any]? = { nil }
        ) {
            self.fingerprint = fingerprint
            self.makeSandbox = makeSandbox
            self.prepareSandbox = prepareSandbox
            self.configureProcess = configureProcess
            self.sessionNewMeta = sessionNewMeta
        }

        // MARK: Internal

        let fingerprint: LaunchFingerprint
        let makeSandbox: @Sendable () throws -> CLIACPSandbox
        let prepareSandbox: @Sendable (CLIACPSandbox) throws -> ()
        let configureProcess: @Sendable (Process, CLIACPSandbox) -> ()
        let sessionNewMeta: @Sendable () -> [String: Any]?
    }

    struct SessionContext {
        let sessionID: String
        let initialConfigOptions: Any?
        let sendRequest: (String, [String: Any]) async throws -> [String: Any]
    }

    /// Runs a short-lived operation (such as model catalog discovery) inside a fresh isolated ACP session.
    func withSession<T>(
        launch: LaunchConfig,
        body: (SessionContext) async throws -> T
    ) async throws
        -> T {
        idleTask?.cancel()
        idleTask = nil

        var activeDaemon: DaemonState?
        var createdSessionID: String?
        defer { finishSessionUse(daemon: activeDaemon, sessionID: createdSessionID) }

        let daemon = try await ensureDaemon(launch: launch)
        activeDaemon = daemon
        try Task.checkCancellation()

        let (sessionID, configOptions) = try await createSession(on: daemon, meta: launch.sessionNewMeta())
        createdSessionID = sessionID
        try Task.checkCancellation()

        let context = SessionContext(
            sessionID: sessionID,
            initialConfigOptions: configOptions,
            sendRequest: { [self] method, params in
                try await sendMappedRequest(
                    sessionID: daemon.sessionID,
                    method: method,
                    params: params,
                    timeout: Self.requestTimeout,
                    closeOnTimeout: false
                )
            }
        )
        return try await body(context)
    }

    /// Runs a single streaming translation turn in a fresh isolated ACP session.
    func translate(
        launch: LaunchConfig,
        prompt: String,
        debugCommand: String? = nil,
        debugLogDirectory: (@Sendable () -> URL)? = nil,
        configureSession: (SessionContext) async throws -> (),
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> CLIACPUsage {
        idleTask?.cancel()
        idleTask = nil
        let startedAt = ProcessInfo.processInfo.systemUptime
        var activeDaemon: DaemonState?
        var createdSessionID: String?
        var activeState: ActiveSession?

        #if AGENT_CLI_DEBUG
        let debugLogger: CLIDebugFileLogger? = if let debugCommand, let debugLogDirectory {
            CLIDebugFileLogger(logDirectory: debugLogDirectory, command: debugCommand, prompt: prompt)
        } else {
            nil
        }
        #endif

        defer {
            activeState?.cancelFallbackTask?.cancel()
            finishSessionUse(daemon: activeDaemon, sessionID: createdSessionID)
        }

        let daemon = try await ensureDaemon(launch: launch)
        activeDaemon = daemon
        try Task.checkCancellation()

        let session: (sessionID: String, configOptions: Any?)
        if let prepared = daemon.prepared {
            daemon.prepared = nil
            session = prepared
        } else {
            session = try await createSession(on: daemon, meta: launch.sessionNewMeta())
        }
        let (sessionID, configOptions) = session
        createdSessionID = sessionID

        let state = ActiveSession(onDelta: onDelta)
        daemon.activeSessions[sessionID] = state
        activeState = state
        try Task.checkCancellation()

        let context = SessionContext(
            sessionID: sessionID,
            initialConfigOptions: configOptions,
            sendRequest: { [self] method, params in
                try await sendMappedRequest(
                    sessionID: daemon.sessionID,
                    method: method,
                    params: params,
                    timeout: Self.requestTimeout,
                    closeOnTimeout: false
                )
            }
        )
        try await configureSession(context)
        try Task.checkCancellation()

        let promptResult = try await executePrompt(prompt, sessionID: sessionID, on: daemon, state: state)
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        let promptUsage = promptResult["usage"] as? [String: Any]
        let usage = CLIACPUsage(
            sessionDurationMs: elapsedMs,
            inputTokens: (promptUsage?["inputTokens"] as? NSNumber)?.intValue,
            outputTokens: (promptUsage?["outputTokens"] as? NSNumber)?.intValue,
            thoughtTokens: (promptUsage?["thoughtTokens"] as? NSNumber)?.intValue,
            cachedReadTokens: (promptUsage?["cachedReadTokens"] as? NSNumber)?.intValue
        )
        #if AGENT_CLI_DEBUG
        if let debugLogger {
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
        }
        #endif
        prepareNextSession(on: daemon, meta: launch.sessionNewMeta())
        return usage
    }

    func shutdown() async {
        resetGeneration &+= 1
        if let startup = startupTask {
            startup.task.cancel()
            _ = try? await startup.task.value
            if startupTask?.id == startup.id { startupTask = nil }
        }
        if let daemon {
            closeDaemon(daemon, error: CancellationError())
        }
        for closeTask in Array(pendingDaemonCloseTasks.values) {
            await closeTask.value
        }
    }

    nonisolated func shutdownSync() {
        connection.terminateSynchronously()
    }

    // MARK: Private

    private final class ActiveSession {
        // MARK: Lifecycle

        init(onDelta: @escaping @Sendable (String) -> ()) {
            self.onDelta = onDelta
        }

        // MARK: Internal

        let promptTag = UUID()
        let onDelta: @Sendable (String) -> ()
        var cancelFallbackTask: Task<(), Never>?
        var isPromptActive = false
        var didYieldText = false
        var unexpectedToolUse = false
    }

    private final class DaemonState {
        // MARK: Lifecycle

        init(sessionID: UUID, fingerprint: LaunchFingerprint, sandbox: CLIACPSandbox) {
            self.sessionID = sessionID
            self.fingerprint = fingerprint
            self.sandbox = sandbox
        }

        // MARK: Internal

        let sessionID: UUID
        let fingerprint: LaunchFingerprint
        let sandbox: CLIACPSandbox
        var initialized = false
        var supportsSessionClose = true
        var retired = false
        var preparing = false
        var prepared: (sessionID: String, configOptions: Any?)?
        var inFlightReservations = 0
        var activeSessions: [String: ActiveSession] = [:]
    }

    private static let requestTimeout: TimeInterval = 20
    private static let promptTimeout: TimeInterval = 120

    private let policy: Policy
    private let connection: CLIJSONRPCConnection
    private var daemon: DaemonState?
    private var startupTask: (id: UUID, fingerprint: LaunchFingerprint, task: Task<DaemonState, Error>)?
    private var idleTimeout = TimeInterval(CLIIdleLifetime.defaultLifetime.rawValue)
    private var enabled = true
    private var runtimeRevision = 0
    private var idleTask: Task<(), Never>?
    private var closeWaiters: [UUID: [UUID: CheckedContinuation<(), Error>]] = [:]
    private var pendingDaemonCloseTasks: [UUID: Task<(), Never>] = [:]
    private var resetGeneration = 0
}

// MARK: - ACP Daemon & RPC

extension CLIACPClient {
    private func finishSessionUse(daemon activeDaemon: DaemonState?, sessionID createdSessionID: String?) {
        if let activeDaemon {
            activeDaemon.inFlightReservations = max(0, activeDaemon.inFlightReservations - 1)
            if let sessionID = createdSessionID {
                activeDaemon.activeSessions.removeValue(forKey: sessionID)
                if activeDaemon.supportsSessionClose {
                    Task { [connection] in
                        try? await connection.sendUnawaitedRequest(
                            sessionID: activeDaemon.sessionID,
                            method: "session/close",
                            params: ["sessionId": sessionID]
                        )
                    }
                } else {
                    activeDaemon.retired = true
                }
            }
            if activeDaemon.retired, activeDaemon.activeSessions.isEmpty, activeDaemon.inFlightReservations == 0 {
                closeDaemon(activeDaemon, error: CancellationError())
            }
        }
        scheduleIdleShutdown()
    }

    private func ensureDaemon(launch: LaunchConfig) async throws -> DaemonState {
        let entryGeneration = resetGeneration
        while true {
            guard resetGeneration == entryGeneration else { throw CancellationError() }
            if let startup = startupTask {
                guard startup.fingerprint == launch.fingerprint else {
                    throw policy.makeCLIError("ACP daemon is starting with different config")
                }
                let ready = try await startup.task.value
                try Task.checkCancellation()
                guard resetGeneration == entryGeneration else { throw CancellationError() }
                guard !ready.retired, daemon === ready else { continue }
                ready.inFlightReservations += 1
                return ready
            }

            if let existing = daemon {
                if existing.fingerprint != launch.fingerprint {
                    guard existing.activeSessions.isEmpty, existing.inFlightReservations == 0 else {
                        throw policy.makeCLIError("Active ACP daemon uses different config")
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
            let sandbox = try launch.makeSandbox()
            var launchedDaemon: DaemonState?
            do {
                try launch.prepareSandbox(sandbox)
                let newDaemon = try await launchDaemon(launch: launch, sandbox: sandbox)
                launchedDaemon = newDaemon
                return try await initializeDaemon(newDaemon)
            } catch {
                if let launchedDaemon {
                    closeDaemon(launchedDaemon, error: error)
                } else {
                    sandbox.remove()
                }
                throw error
            }
        }
        startupTask = (startupID, launch.fingerprint, task)
        let ready = try await task.value
        try Task.checkCancellation()
        guard resetGeneration == entryGeneration else { throw CancellationError() }
        guard !ready.retired, daemon === ready else {
            return try await ensureDaemon(launch: launch)
        }
        ready.inFlightReservations += 1
        return ready
    }

    private func launchDaemon(launch: LaunchConfig, sandbox: CLIACPSandbox) async throws -> DaemonState {
        let mapTermination = policy.mapTerminationError
        let sessionID = try await connection.connect(
            configure: { child in
                launch.configureProcess(child, sandbox)
            },
            onSyncTerminate: { sandbox.remove() },
            mapTerminationError: { stderr in
                mapTermination(CLIEnvironment.cleanedStderr(String(data: stderr, encoding: .utf8) ?? ""))
            },
            onMessage: { [weak self] sessionID, message in
                await self?.handleRPCMessage(message, sessionID: sessionID)
            },
            onTerminated: { [weak self] sessionID, stderr in
                await self?.handleTermination(sessionID: sessionID, stderr: stderr)
            }
        )
        let state = DaemonState(sessionID: sessionID, fingerprint: launch.fingerprint, sandbox: sandbox)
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
        if policy.strictProtocolVersion1 {
            guard CLIACPParser.isSupportedProtocolVersion(initResult["protocolVersion"]) else {
                throw policy.makeCLIError("ACP initialize returned unsupported protocolVersion")
            }
        } else if initResult["protocolVersion"] == nil {
            throw policy.makeCLIError("ACP initialize missing protocolVersion")
        }
        let agentCaps = initResult["agentCapabilities"] as? [String: Any]
        let sessionCaps = (agentCaps?["sessionCapabilities"] as? [String: Any])
            ?? (agentCaps?["session_capabilities"] as? [String: Any])
        target.supportsSessionClose = sessionCaps?["close"] != nil
        target.initialized = true
        return target
    }

    private func createSession(
        on target: DaemonState,
        meta: [String: Any]?
    ) async throws
        -> (sessionID: String, configOptions: Any?) {
        var params: [String: Any] = [
            "cwd": target.sandbox.workingDirectory.path,
            "mcpServers": [] as [Any],
        ]
        if let meta { params["_meta"] = meta }
        let result = try await sendMappedRequest(
            sessionID: target.sessionID,
            method: "session/new",
            params: params,
            timeout: Self.requestTimeout,
            closeOnTimeout: false
        )
        guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
            throw policy.makeCLIError("ACP session/new missing sessionId")
        }
        return (sessionID, result["configOptions"])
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
                    tag: state.promptTag,
                    timeout: Self.promptTimeout,
                    closeOnTimeout: false
                )
            } onCancel: { [weak self] in
                Task { await self?.cancelACPSession(acpSessionID, daemonSessionID: target.sessionID) }
            }
        } catch {
            if state.unexpectedToolUse { throw policy.makeUnexpectedToolUseError() }
            if error is URLError {
                await cancelACPSession(acpSessionID, daemonSessionID: target.sessionID)
            }
            throw error
        }

        if state.unexpectedToolUse { throw policy.makeUnexpectedToolUseError() }
        if let completionError = CLIACPParser.validatePromptCompletion(
            stopReason: promptResult["stopReason"] as? String,
            didYieldText: state.didYieldText,
            serviceName: policy.serviceName,
            makeError: policy.makeCLIError
        ) {
            throw completionError
        }
        return promptResult
    }

    private func sendMappedRequest(
        sessionID: UUID,
        method: String,
        params: [String: Any],
        tag: UUID? = nil,
        timeout: TimeInterval,
        closeOnTimeout: Bool = true
    ) async throws
        -> [String: Any] {
        do {
            return try await connection.sendRequest(
                sessionID: sessionID,
                method: method,
                params: params,
                tag: tag,
                timeout: timeout,
                closeOnTimeout: closeOnTimeout
            )
        } catch let CLIJSONRPCError.remoteError(code, message) {
            throw policy.mapRemoteError(code, message.isEmpty ? "ACP request failed" : message)
        } catch CLIJSONRPCError.timeout {
            throw URLError(.timedOut)
        } catch CLIJSONRPCError.notConnected {
            throw policy.makeCLIError("ACP daemon is not running")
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
              active.cancelFallbackTask == nil
        else { return }
        let promptTag = active.promptTag
        active.cancelFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.connection.cancelRequests(tag: promptTag)
        }
    }

    private func handleRPCMessage(_ message: CLIJSONRPCMessage, sessionID: UUID) async {
        guard let daemon, daemon.sessionID == sessionID else { return }
        switch message {
        case let .serverRequest(id, method, params):
            switch policy.respondToServerRequest(method, params) {
            case let .result(result):
                try? await connection.sendResultResponse(sessionID: sessionID, id: id, result: result)
            case let .error(code, message):
                try? await connection.sendErrorResponse(sessionID: sessionID, id: id, code: code, message: message)
            }
            if let acpSessionID = params["sessionId"] as? String,
               let active = daemon.activeSessions[acpSessionID] {
                active.isPromptActive = false
                active.unexpectedToolUse = true
                await cancelACPSession(acpSessionID, daemonSessionID: sessionID)
            }

        case let .notification(method, params):
            switch CLIACPParser.parseNotification(
                method: method,
                params: params,
                requireMessageID: policy.requireMessageID
            ) {
            case let .textDelta(acpSessionID, delta):
                guard let active = daemon.activeSessions[acpSessionID], active.isPromptActive else { return }
                active.didYieldText = true
                active.onDelta(delta)

            case let .unexpectedToolUse(acpSessionID):
                guard let active = daemon.activeSessions[acpSessionID] else { return }
                active.isPromptActive = false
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
        closeDaemon(daemon, error: policy.mapTerminationError(message), terminate: false)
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
        guard pendingDaemonCloseTasks[target.sessionID] == nil else { return }

        let generationAtStart = resetGeneration
        pendingDaemonCloseTasks[target.sessionID] = Task { [weak self, connection, sandbox = target.sandbox] in
            await connection.closeAndWait(sessionID: target.sessionID, error: error, terminate: terminate)
            sandbox.remove()
            await self?.finishDaemonClose(sessionID: target.sessionID, generationAtStart: generationAtStart)
        }
    }

    private func finishDaemonClose(sessionID: UUID, generationAtStart: Int) {
        pendingDaemonCloseTasks.removeValue(forKey: sessionID)
        if let waiters = closeWaiters.removeValue(forKey: sessionID) {
            let isReset = resetGeneration != generationAtStart
            for continuation in waiters.values {
                if isReset {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func waitForDaemonClose(sessionID: UUID) async throws {
        guard daemon?.sessionID == sessionID || pendingDaemonCloseTasks[sessionID] != nil else { return }
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard daemon?.sessionID == sessionID || pendingDaemonCloseTasks[sessionID] != nil else {
                    return continuation.resume()
                }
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

    /// Warm on first activation, never on unrelated settings changes after idle expiry.
    func configure(enabled: Bool, timeout: TimeInterval, revision: Int) -> Bool {
        guard revision > runtimeRevision else { return false }
        let initial = runtimeRevision == 0
        runtimeRevision = revision
        guard initial || self.enabled != enabled || idleTimeout != timeout else { return false }
        let activate = enabled && (initial || !self.enabled)
        self.enabled = enabled
        idleTimeout = timeout
        scheduleIdleShutdown()
        return activate
    }

    func warm(_ launch: LaunchConfig) async {
        guard enabled, daemon == nil, startupTask == nil,
              let target = try? await ensureDaemon(launch: launch) else { return }
        prepareNextSession(on: target, meta: launch.sessionNewMeta())
        finishSessionUse(daemon: target, sessionID: nil)
    }

    /// Only an untouched session belongs in the slot. A foreground request never waits for it.
    private func prepareNextSession(on target: DaemonState, meta: [String: Any]?) {
        guard enabled, daemon === target, target.supportsSessionClose,
              !target.preparing, target.prepared == nil else { return }
        target.preparing = true
        Task {
            defer { target.preparing = false }
            guard daemon === target, enabled else { return }
            target.prepared = try? await createSession(on: target, meta: meta)
        }
    }

    private func scheduleIdleShutdown() {
        guard let daemon, daemon.activeSessions.isEmpty, daemon.inFlightReservations == 0 else { return }
        idleTask?.cancel()
        guard enabled else {
            closeDaemon(daemon, error: CancellationError())
            return
        }
        let timeout = idleTimeout
        guard timeout > 0 else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() {
        guard !Task.isCancelled else { return }
        guard let daemon, daemon.activeSessions.isEmpty, daemon.inFlightReservations == 0 else { return }
        closeDaemon(daemon, error: CancellationError())
    }
}
