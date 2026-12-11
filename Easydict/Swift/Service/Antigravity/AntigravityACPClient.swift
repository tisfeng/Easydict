//
//  AntigravityACPClient.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - AntigravityACPClient

/// Owns a long-lived `agy acp --stdio` daemon with isolated per-query ACP sessions.
actor AntigravityACPClient {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    struct TranslationRequest {
        let prompt: String
        let model: String
        let savedEffort: String
        let binaryPath: String
        let environment: [String: String]
    }

    static let shared = AntigravityACPClient()

    func fetchModelCatalog() async throws -> CLIModelCatalogSnapshot {
        guard let binaryPath = AntigravityCLI.detectBinaryPath() else {
            throw AntigravityCLIError.notInstalled
        }
        try Task.checkCancellation()

        let environment = AntigravityCLI.resolveEnvironment()
        guard try AntigravityCLI.supportsACP(binary: binaryPath, environment: environment) else {
            throw AntigravityCLIError.acpUnsupported
        }
        try Task.checkCancellation()

        let fingerprint = LaunchFingerprint.make(binaryPath: binaryPath, environment: environment)
        idleTask?.cancel()
        idleTask = nil

        var activeDaemon: DaemonState?
        var createdSessionID: String?

        defer {
            finishSessionUse(daemon: activeDaemon, sessionID: createdSessionID)
        }

        let daemon = try await ensureDaemon(fingerprint: fingerprint, environment: environment)
        activeDaemon = daemon
        try Task.checkCancellation()

        let (sessionID, initialConfig) = try await createSession(on: daemon)
        createdSessionID = sessionID
        try Task.checkCancellation()

        let defaultModelID = initialConfig.currentModelID
        var models: [CLIModel] = []
        models.reserveCapacity(initialConfig.availableModelIDs.count)

        for modelID in initialConfig.availableModelIDs {
            try Task.checkCancellation()
            let efforts: [String]
            if modelID == initialConfig.currentModelID {
                efforts = initialConfig.supportedThoughtLevels
            } else {
                let response = try await sendMappedRequest(
                    sessionID: daemon.sessionID,
                    method: "session/set_config_option",
                    params: ["sessionId": sessionID, "configId": "model", "value": modelID],
                    timeout: Self.requestTimeout,
                    closeOnTimeout: false
                )
                efforts = AntigravityACPParser.parseConfigOptions(response["configOptions"]).supportedThoughtLevels
            }

            models.append(CLIModel(
                id: modelID,
                supportedReasoningEfforts: efforts,
                isDefault: defaultModelID != nil && modelID == defaultModelID,
                supportsImages: false
            ))
        }

        guard !models.isEmpty else {
            throw AntigravityCLIError.cliError(message: String(localized: "service.antigravity_cli.cli_error.unknown"))
        }

        return CLIModelCatalogSnapshot(models: models, defaultModelID: defaultModelID, fetchedAt: Date())
    }

    func translate(
        _ request: TranslationRequest,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> AntigravityUsage {
        let fingerprint = LaunchFingerprint.make(
            binaryPath: request.binaryPath,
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
            logDirectory: { AppPathManager.current.antigravityCLILogDirectory },
            command: "\(request.binaryPath) acp --stdio",
            prompt: request.prompt
        )
        #endif

        defer {
            activeState?.cancelFallbackTask?.cancel()
            finishSessionUse(daemon: activeDaemon, sessionID: createdSessionID)
        }

        let daemon = try await ensureDaemon(fingerprint: fingerprint, environment: request.environment)
        activeDaemon = daemon
        try Task.checkCancellation()

        let (sessionID, initialConfig) = try await createSession(on: daemon)
        createdSessionID = sessionID

        let state = ActiveSession(onDelta: onDelta)
        daemon.activeSessions[sessionID] = state
        activeState = state
        try Task.checkCancellation()

        try await configureSession(
            sessionID,
            initialConfig: initialConfig,
            on: daemon,
            model: request.model,
            savedEffort: request.savedEffort
        )
        try Task.checkCancellation()

        let promptResult = try await executePrompt(request.prompt, sessionID: sessionID, on: daemon, state: state)
        let elapsedMs = max(0, Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        let promptUsage = promptResult["usage"] as? [String: Any]
        let usage = AntigravityUsage(
            sessionDurationMs: elapsedMs,
            inputTokens: (promptUsage?["inputTokens"] as? NSNumber)?.intValue,
            outputTokens: (promptUsage?["outputTokens"] as? NSNumber)?.intValue,
            thoughtTokens: (promptUsage?["thoughtTokens"] as? NSNumber)?.intValue,
            cachedReadTokens: (promptUsage?["cachedReadTokens"] as? NSNumber)?.intValue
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
        resetGeneration &+= 1
        if let startup = startupTask {
            startup.task.cancel()
            _ = try? await startup.task.value
            startupTask = nil
        }
        if let daemon {
            closeDaemon(daemon, error: CancellationError())
        }
        for closeTask in Array(pendingDaemonCloseTasks.values) {
            await closeTask.value
        }
        await flushPendingConversationCleanup()
    }

    nonisolated func shutdownSync() {
        connection.terminateSynchronously()
        for batch in cleanupTracker.snapshotAllAndClear() {
            AntigravityCLI.cleanConversations(
                sessionIDs: batch.sessionIDs,
                binaryPath: batch.binaryPath,
                environment: batch.environment,
                timeout: 2
            )
        }
    }

    // MARK: Private

    private struct LaunchFingerprint: Equatable {
        let binaryPath: String
        let modified: Date?
        let size: Int?
        let environment: [String: String]

        static func make(binaryPath: String, environment: [String: String]) -> LaunchFingerprint {
            let resolved = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath()
            let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            var filteredEnv: [String: String] = [:]
            for key in AntigravityCLI.shellKeys {
                if let value = environment[key] { filteredEnv[key] = value }
            }
            return LaunchFingerprint(
                binaryPath: resolved.path,
                modified: meta?.contentModificationDate,
                size: meta?.fileSize,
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

        let promptTag = UUID()
        let onDelta: @Sendable (String) -> ()
        var cancelFallbackTask: Task<(), Never>?
        var isPromptActive = false
        var didYieldText = false
        var unexpectedToolUse = false
    }

    private final class DaemonState {
        // MARK: Lifecycle

        init(
            sessionID: UUID,
            fingerprint: LaunchFingerprint,
            environment: [String: String],
            sandbox: AntigravityCLI.Sandbox
        ) {
            self.sessionID = sessionID
            self.fingerprint = fingerprint
            self.environment = environment
            self.sandbox = sandbox
        }

        // MARK: Internal

        let sessionID: UUID
        let fingerprint: LaunchFingerprint
        let environment: [String: String]
        let sandbox: AntigravityCLI.Sandbox
        var initialized = false
        var supportsSessionClose = true
        var retired = false
        var inFlightReservations = 0
        var activeSessions: [String: ActiveSession] = [:]
        var deferredCleanupSessionIDs: [String] = []
    }

    private static let idleTimeout: TimeInterval = 1800
    private static let requestTimeout: TimeInterval = 20
    private static let promptTimeout: TimeInterval = 120

    private let connection = CLIJSONRPCConnection(
        queueLabel: "com.easydict.antigravity-acp-io",
        includeJSONRPCVersion: true
    )
    private let cleanupTracker = AntigravitySessionCleanupTracker()
    private var daemon: DaemonState?
    private var startupTask: (id: UUID, fingerprint: LaunchFingerprint, task: Task<DaemonState, Error>)?
    private var idleTask: Task<(), Never>?
    private var closeWaiters: [UUID: [UUID: CheckedContinuation<(), Error>]] = [:]
    private var pendingDaemonCloseTasks: [UUID: Task<(), Never>] = [:]
    private var pendingSessionCloseTasks: [String: Task<(), Never>] = [:]
    private var cleanupTask: Task<(), Never>?
    private var resetGeneration = 0

    private func finishSessionUse(daemon activeDaemon: DaemonState?, sessionID createdSessionID: String?) {
        if let activeDaemon {
            activeDaemon.inFlightReservations = max(0, activeDaemon.inFlightReservations - 1)
            if let sessionID = createdSessionID {
                activeDaemon.activeSessions.removeValue(forKey: sessionID)
                if activeDaemon.supportsSessionClose {
                    let closeTask = Task { [weak self, connection] in
                        let closed = (try? await connection.sendRequest(
                            sessionID: activeDaemon.sessionID,
                            method: "session/close",
                            params: ["sessionId": sessionID],
                            timeout: 2,
                            closeOnTimeout: false
                        )) != nil
                        await self?.completeSessionClose(sessionID, daemon: activeDaemon, closedCleanly: closed)
                    }
                    pendingSessionCloseTasks[sessionID] = closeTask
                } else {
                    activeDaemon.retired = true
                    activeDaemon.deferredCleanupSessionIDs.append(sessionID)
                }
            }
            if activeDaemon.retired, activeDaemon.activeSessions.isEmpty, activeDaemon.inFlightReservations == 0 {
                closeDaemon(activeDaemon, error: CancellationError())
            }
        }
        scheduleIdleShutdown()
    }

    private func completeSessionClose(_ sessionID: String, daemon target: DaemonState, closedCleanly: Bool) async {
        pendingSessionCloseTasks.removeValue(forKey: sessionID)
        if closedCleanly {
            enqueueConversationCleanup([sessionID])
            return
        }
        if let daemonCloseTask = pendingDaemonCloseTasks[target.sessionID] {
            await daemonCloseTask.value
            enqueueConversationCleanup([sessionID])
            return
        }
        guard daemon === target else {
            enqueueConversationCleanup([sessionID])
            return
        }
        target.retired = true
        target.deferredCleanupSessionIDs.append(sessionID)
        if target.activeSessions.isEmpty, target.inFlightReservations == 0 {
            closeDaemon(target, error: CancellationError())
        }
    }

    private func enqueueConversationCleanup(_ sessionIDs: [String]) {
        guard !sessionIDs.isEmpty else { return }
        for sessionID in sessionIDs {
            cleanupTracker.markPendingAsync(sessionID)
        }
        guard cleanupTask == nil else { return }
        cleanupTask = Task { [weak self] in
            await self?.drainConversationCleanup()
        }
    }

    private func flushPendingConversationCleanup() async {
        while !pendingSessionCloseTasks.isEmpty || cleanupTracker.hasPendingAsyncWork() || cleanupTask != nil {
            for task in Array(pendingSessionCloseTasks.values) {
                await task.value
            }
            if cleanupTask == nil, cleanupTracker.hasPendingAsyncWork() {
                cleanupTask = Task { [weak self] in
                    await self?.drainConversationCleanup()
                }
            }
            if let cleanupTask {
                await cleanupTask.value
            }
        }
    }

    private func drainConversationCleanup() async {
        defer { cleanupTask = nil }
        while let batch = cleanupTracker.takeAsyncBatch() {
            let succeeded = await Task.detached(priority: .utility) {
                AntigravityCLI.cleanConversations(
                    sessionIDs: batch.sessionIDs,
                    binaryPath: batch.binaryPath,
                    environment: batch.environment
                )
            }.value
            cleanupTracker.finishAsyncBatch(batch.sessionIDs, succeeded: succeeded)
        }
    }
}

// MARK: - ACP Session & RPC

extension AntigravityACPClient {
    private func ensureDaemon(
        fingerprint: LaunchFingerprint,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        let entryGeneration = resetGeneration
        while true {
            guard resetGeneration == entryGeneration else { throw CancellationError() }
            if let startup = startupTask {
                guard startup.fingerprint == fingerprint else {
                    throw AntigravityCLIError.cliError(message: "ACP daemon is starting with different config")
                }
                let ready = try await startup.task.value
                try Task.checkCancellation()
                guard resetGeneration == entryGeneration else { throw CancellationError() }
                guard !ready.retired, daemon === ready else { continue }
                ready.inFlightReservations += 1
                return ready
            }

            if let existing = daemon {
                if existing.fingerprint != fingerprint {
                    guard existing.activeSessions.isEmpty, existing.inFlightReservations == 0 else {
                        throw AntigravityCLIError.cliError(message: "Active ACP daemon uses different config")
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
            let sandbox = try AntigravityCLI.makeSandboxDirectory()
            var launchedDaemon: DaemonState?
            do {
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
                    AntigravityCLI.removeSandbox(sandbox)
                }
                throw error
            }
        }
        startupTask = (startupID, fingerprint, task)
        let ready = try await task.value
        try Task.checkCancellation()
        guard resetGeneration == entryGeneration else { throw CancellationError() }
        guard !ready.retired, daemon === ready else {
            return try await ensureDaemon(fingerprint: fingerprint, environment: environment)
        }
        ready.inFlightReservations += 1
        return ready
    }

    private func launchDaemon(
        fingerprint: LaunchFingerprint,
        sandbox: AntigravityCLI.Sandbox,
        environment: [String: String]
    ) async throws
        -> DaemonState {
        let arguments = [
            "acp",
            "--stdio",
            "--include-default-customizations=false",
            "--sandbox",
            "--disable-telemetry",
        ]

        let sessionID = try await connection.connect(
            configure: { child in
                child.executableURL = URL(fileURLWithPath: fingerprint.binaryPath)
                child.arguments = arguments
                child.environment = environment
                child.currentDirectoryURL = sandbox.workingDirectory
            },
            onSyncTerminate: { AntigravityCLI.removeSandbox(sandbox) },
            mapTerminationError: { stderr in
                AntigravityCLI.classifyError(
                    message: CLIEnvironment.cleanedStderr(String(data: stderr, encoding: .utf8) ?? "")
                )
            },
            onMessage: { [weak self] sessionID, message in
                await self?.handleRPCMessage(message, sessionID: sessionID)
            },
            onTerminated: { [weak self] sessionID, stderr in
                await self?.handleTermination(sessionID: sessionID, stderr: stderr)
            }
        )
        let state = DaemonState(
            sessionID: sessionID,
            fingerprint: fingerprint,
            environment: environment,
            sandbox: sandbox
        )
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
        guard AntigravityACPParser.isSupportedProtocolVersion(initResult["protocolVersion"]) else {
            throw AntigravityCLIError.cliError(message: "ACP initialize returned unsupported protocolVersion")
        }
        let agentCaps = initResult["agentCapabilities"] as? [String: Any]
        let sessionCapabilities = (agentCaps?["sessionCapabilities"] as? [String: Any])
            ?? (agentCaps?["session_capabilities"] as? [String: Any])
        target.supportsSessionClose = sessionCapabilities?["close"] != nil
        target.initialized = true
        return target
    }

    private func createSession(on target: DaemonState) async throws
        -> (sessionID: String, config: AntigravityACPParser.ConfigOptionsState) {
        let result = try await sendMappedRequest(
            sessionID: target.sessionID,
            method: "session/new",
            params: [
                "cwd": target.sandbox.workingDirectory.path,
                "mcpServers": [] as [Any],
                "_meta": [
                    "antigravity": [
                        "systemPrompt": [
                            "append": AntigravityCLI.translationInstructions,
                        ],
                    ],
                ],
            ],
            timeout: Self.requestTimeout,
            closeOnTimeout: false
        )
        guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
            throw AntigravityCLIError.cliError(message: "ACP session/new missing sessionId")
        }
        cleanupTracker.record(
            sessionID: sessionID,
            binaryPath: target.fingerprint.binaryPath,
            environment: target.environment
        )
        let config = AntigravityACPParser.parseConfigOptions(result["configOptions"])
        return (sessionID, config)
    }

    private func configureSession(
        _ acpSessionID: String,
        initialConfig: AntigravityACPParser.ConfigOptionsState,
        on target: DaemonState,
        model: String,
        savedEffort: String
    ) async throws {
        var config = initialConfig
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedModel.isEmpty, config.currentModelID != trimmedModel {
            let response = try await sendMappedRequest(
                sessionID: target.sessionID,
                method: "session/set_config_option",
                params: ["sessionId": acpSessionID, "configId": "model", "value": trimmedModel],
                timeout: Self.requestTimeout,
                closeOnTimeout: false
            )
            config = AntigravityACPParser.parseConfigOptions(response["configOptions"])
            if config.currentModelID != trimmedModel {
                throw AntigravityCLIError.modelUnavailable(message: "Unknown model ID: \(trimmedModel)")
            }
        }

        if let targetEffort = CLIReasoningEffort.resolvedEffort(
            saved: savedEffort,
            supported: config.supportedThoughtLevels
        ), config.currentThoughtLevel != targetEffort {
            let response = try await sendMappedRequest(
                sessionID: target.sessionID,
                method: "session/set_config_option",
                params: ["sessionId": acpSessionID, "configId": "thought_level", "value": targetEffort],
                timeout: Self.requestTimeout,
                closeOnTimeout: false
            )
            config = AntigravityACPParser.parseConfigOptions(response["configOptions"])
            if config.currentThoughtLevel != targetEffort {
                throw AntigravityCLIError.modelUnavailable(message: "Unsupported thought_level: \(targetEffort)")
            }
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
                    tag: state.promptTag,
                    timeout: Self.promptTimeout,
                    closeOnTimeout: false
                )
            } onCancel: { [weak self] in
                Task { await self?.cancelACPSession(acpSessionID, daemonSessionID: target.sessionID) }
            }
        } catch {
            if state.unexpectedToolUse { throw AntigravityCLIError.unexpectedToolUse }
            if error is URLError {
                await cancelACPSession(acpSessionID, daemonSessionID: target.sessionID)
            }
            throw error
        }

        if state.unexpectedToolUse { throw AntigravityCLIError.unexpectedToolUse }
        if let completionError = AntigravityACPParser.validatePromptCompletion(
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
            throw AntigravityCLI.classifyError(code: code, message: message.isEmpty ? "ACP request failed" : message)
        } catch CLIJSONRPCError.timeout {
            throw URLError(.timedOut)
        } catch CLIJSONRPCError.notConnected {
            throw AntigravityCLIError.cliError(message: "ACP daemon is not running")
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
            if method == "session/request_permission" {
                try? await connection.sendResultResponse(
                    sessionID: sessionID,
                    id: id,
                    result: AntigravityACPParser.permissionDenialResult(params: params)
                )
            } else {
                try? await connection.sendErrorResponse(
                    sessionID: sessionID,
                    id: id,
                    code: -32601,
                    message: "Method not supported"
                )
            }
            if let acpSessionID = params["sessionId"] as? String,
               let active = daemon.activeSessions[acpSessionID] {
                active.isPromptActive = false
                active.unexpectedToolUse = true
                await cancelACPSession(acpSessionID, daemonSessionID: sessionID)
            }

        case let .notification(method, params):
            switch AntigravityACPParser.parseNotification(method: method, params: params) {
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
        closeDaemon(daemon, error: AntigravityCLI.classifyError(message: message), terminate: false)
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

        let deferredIDs = target.deferredCleanupSessionIDs
        target.deferredCleanupSessionIDs.removeAll()
        let generationAtStart = resetGeneration

        pendingDaemonCloseTasks[target.sessionID] = Task { [weak self, connection, sandbox = target.sandbox] in
            await connection.close(sessionID: target.sessionID, error: error, terminate: terminate)
            AntigravityCLI.removeSandbox(sandbox)
            await self?.finishDaemonClose(
                sessionID: target.sessionID,
                deferredCleanupIDs: deferredIDs,
                generationAtStart: generationAtStart
            )
        }
    }

    private func finishDaemonClose(
        sessionID: UUID,
        deferredCleanupIDs: [String],
        generationAtStart: Int
    ) {
        pendingDaemonCloseTasks.removeValue(forKey: sessionID)
        if !deferredCleanupIDs.isEmpty {
            enqueueConversationCleanup(deferredCleanupIDs)
        }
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
