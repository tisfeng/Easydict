//
//  GitHubCopilotACPClient.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/09.
//

import AppKit
import Foundation

// MARK: - GitHubCopilotACPFallbackError

/// Signals an ACP transport/protocol failure before any text was yielded,
/// allowing callers to fall back cleanly to one-shot `copilot -p`.
struct GitHubCopilotACPFallbackError: Error {
    let underlying: Error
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

/// Pure JSON-RPC / ACP message parser for `copilot --acp --stdio`.
enum GitHubCopilotACPParser {
    // MARK: Internal

    enum Message: @unchecked Sendable {
        case response(id: Int, result: [String: Any]?, errorMessage: String?)
        case serverRequest(id: Any, method: String, sessionID: String?)
        case sessionTextDelta(sessionID: String, delta: String)
        case sessionUnexpectedToolUse(sessionID: String)
        case ignored
    }

    static func parseMessage(_ data: Data) -> Message? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let method = object["method"] as? String
        if let rawID = object["id"] {
            if let method {
                let params = object["params"] as? [String: Any]
                return .serverRequest(
                    id: rawID,
                    method: method,
                    sessionID: params?["sessionId"] as? String
                )
            }
            if let numericID = integerID(rawID) {
                if let error = object["error"] as? [String: Any] {
                    let message = (error["message"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return .response(id: numericID, result: nil, errorMessage: message ?? "ACP request failed")
                }
                return .response(id: numericID, result: object["result"] as? [String: Any] ?? [:], errorMessage: nil)
            }
        }

        guard method == "session/update",
              let params = object["params"] as? [String: Any],
              let sessionID = params["sessionId"] as? String, !sessionID.isEmpty,
              let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String
        else {
            return .ignored
        }

        switch kind {
        case "agent_message_chunk":
            // Only forward real model chunks tagged with `messageId`; startup capability
            // notices (`Info: Disabled tools: ...`) omit `messageId`.
            guard let messageID = update["messageId"] as? String, !messageID.isEmpty,
                  let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text" || content["type"] == nil,
                  let text = content["text"] as? String, !text.isEmpty
            else {
                return .ignored
            }
            return .sessionTextDelta(sessionID: sessionID, delta: text)

        case "tool_call", "tool_call_update":
            return .sessionUnexpectedToolUse(sessionID: sessionID)

        default:
            return .ignored
        }
    }

    /// Evaluates the ACP `session/prompt` `stopReason` after all updates arrive.
    static func validatePromptCompletion(
        stopReason: String?,
        didYieldText: Bool
    )
        -> Error? {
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

    // MARK: Private

    private static func integerID(_ rawID: Any) -> Int? {
        if let number = rawID as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number) {
            return number.intValue
        }
        return nil
    }
}

// MARK: - ACPLaunchFingerprint

private struct ACPLaunchFingerprint: Equatable {
    let binaryPath: String
    let modified: Date?
    let size: Int?
    let isolationArguments: [String]
    let authData: Data?
    let environment: [String: String]

    static func make(
        params: GitHubCopilotRequestParameters,
        authData: Data?
    )
        -> ACPLaunchFingerprint {
        let resolved = URL(fileURLWithPath: params.binaryPath).resolvingSymlinksInPath()
        let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return ACPLaunchFingerprint(
            binaryPath: resolved.path,
            modified: meta?.contentModificationDate,
            size: meta?.fileSize,
            isolationArguments: params.isolationArguments,
            authData: authData,
            environment: GitHubCopilotEnvironment.fingerprintEnvironment(params.environment)
        )
    }
}

// MARK: - ACPPendingRequest

private struct ACPPendingRequest {
    let sessionID: UUID
    let continuation: CheckedContinuation<[String: Any], Error>
    let timeoutTask: Task<(), Never>
    let mapError: @Sendable (String) -> Error
}

// MARK: - ACPActiveSession

private final class ACPActiveSession {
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
    var didYieldText = false
    var unexpectedToolUse = false
}

// MARK: - ACPMessageChannel

private final class ACPMessageChannel: @unchecked Sendable {
    // MARK: Lifecycle

    init() {
        var captured: AsyncStream<Data>.Continuation?
        self.stream = AsyncStream { captured = $0 }
        self.continuation = captured!
    }

    // MARK: Internal

    let stream: AsyncStream<Data>
    let continuation: AsyncStream<Data>.Continuation
}

// MARK: - ACPDaemonSession

private final class ACPDaemonSession {
    // MARK: Lifecycle

    init(
        fingerprint: ACPLaunchFingerprint,
        process: CLIJSONLProcess,
        sandbox: GitHubCopilotRunner.Sandbox
    ) {
        self.fingerprint = fingerprint
        self.process = process
        self.sandbox = sandbox
    }

    // MARK: Internal

    let identifier = UUID()
    let fingerprint: ACPLaunchFingerprint
    let process: CLIJSONLProcess
    let sandbox: GitHubCopilotRunner.Sandbox
    let messages = ACPMessageChannel()
    var initialized = false
    var supportsSessionClose = true
    var retired = false
    var messageTask: Task<(), Never>?
    var readiness: [CheckedContinuation<(), Error>] = []
    var activeSessions: [String: ACPActiveSession] = [:]
}

// MARK: - ACPTerminationGuard

/// Synchronously terminates the daemon and removes its sandbox during `NSApplication.willTerminate`.
private final class ACPTerminationGuard: @unchecked Sendable {
    // MARK: Internal

    func register(process: CLIJSONLProcess, sandbox: GitHubCopilotRunner.Sandbox) {
        lock.withLock {
            currentProcess = process
            currentSandbox = sandbox
        }
    }

    func clear(sandbox: GitHubCopilotRunner.Sandbox) {
        lock.withLock {
            if currentSandbox?.root == sandbox.root {
                currentProcess = nil
                currentSandbox = nil
            }
        }
    }

    func terminateSynchronously() {
        let (process, sandbox) = lock.withLock { () -> (CLIJSONLProcess?, GitHubCopilotRunner.Sandbox?) in
            let captured = (currentProcess, currentSandbox)
            currentProcess = nil
            currentSandbox = nil
            return captured
        }
        process?.terminate()
        if let sandbox {
            GitHubCopilotRunner.removeSandbox(sandbox)
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var currentProcess: CLIJSONLProcess?
    private var currentSandbox: GitHubCopilotRunner.Sandbox?
}

// MARK: - GitHubCopilotACPClient

/// Owns an on-demand, long-lived `copilot --acp --stdio` daemon with isolated
/// per-query ACP sessions, reusing warm startup across consecutive translations.
actor GitHubCopilotACPClient {
    // MARK: Lifecycle

    private init() {
        let guardRef = terminationGuard
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            guardRef.terminateSynchronously()
            Task { await GitHubCopilotACPClient.shared.shutdown() }
        }
    }

    // MARK: Internal

    static let shared = GitHubCopilotACPClient()

    /// Runs one isolated translation prompt over a pooled `copilot --acp --stdio` session.
    func run(
        _ params: GitHubCopilotRequestParameters,
        logger: CLIRunLogger?,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let authData = try GitHubCopilotEnvironment.encodedAuthenticationData(environment: params.environment)
        let fingerprint = ACPLaunchFingerprint.make(params: params, authData: authData)

        idleTask?.cancel()
        idleTask = nil

        logger?.start()
        let startedAt = ProcessInfo.processInfo.systemUptime
        var activeDaemon: ACPDaemonSession?
        var createdSessionID: String?
        var activeState: ACPActiveSession?
        var didFinishLogger = false

        func finishLogger(stderr: String, exitCode: Int) {
            guard !didFinishLogger else { return }
            didFinishLogger = true
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            logger?.finish(stderr: stderr, exitCode: exitCode, duration: elapsed)
        }

        defer {
            activeState?.cancelFallbackTask?.cancel()
            if let daemon = activeDaemon, let sessionID = createdSessionID {
                daemon.activeSessions.removeValue(forKey: sessionID)
                if daemon.supportsSessionClose {
                    sendWithoutWaiting(
                        process: daemon.process,
                        method: "session/close",
                        params: ["sessionId": sessionID]
                    )
                } else {
                    daemon.retired = true
                    if daemon.activeSessions.isEmpty {
                        failDaemon(daemon, error: CancellationError(), terminate: true)
                    }
                }
            }
            finishLogger(stderr: "ACP request aborted", exitCode: 1)
            scheduleIdleShutdown()
        }

        do {
            let daemon = try await ensureSession(
                fingerprint: fingerprint,
                authData: authData,
                environment: params.environment
            )
            activeDaemon = daemon
            try Task.checkCancellation()

            let sessionID = try await createSession(on: daemon)
            createdSessionID = sessionID

            let state = ACPActiveSession(onDelta: onDelta, logger: logger)
            daemon.activeSessions[sessionID] = state
            activeState = state
            try Task.checkCancellation()

            try await configureSession(sessionID, on: daemon, model: params.model, effort: params.effort)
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
                failDaemon(activeDaemon, error: error, terminate: true)
            }
            finishLogger(stderr: error.localizedDescription, exitCode: 1)
            throw error
        } catch {
            finishLogger(stderr: error.localizedDescription, exitCode: 1)
            throw error
        }
    }

    /// Terminates any running daemon and removes its sandbox directory.
    func shutdown() {
        stopDaemon(error: CancellationError())
    }

    // MARK: Private

    private static let idleTimeout: TimeInterval = 300
    private static let requestTimeout: TimeInterval = 20
    private static let promptTimeout: TimeInterval = 120

    private let terminationGuard = ACPTerminationGuard()
    private var daemon: ACPDaemonSession?
    private var nextRequestID = 1
    private var pendingRequests: [Int: ACPPendingRequest] = [:]
    private var idleTask: Task<(), Never>?
}

// MARK: - Session & Transport Helpers

extension GitHubCopilotACPClient {
    private func createSession(on daemon: ACPDaemonSession) async throws -> String {
        do {
            let result = try await request(
                daemon: daemon,
                method: "session/new",
                params: [
                    "cwd": daemon.sandbox.workingDirectory.path,
                    "mcpServers": [] as [Any],
                ],
                timeout: Self.requestTimeout
            )
            guard let sessionID = result["sessionId"] as? String, !sessionID.isEmpty else {
                throw GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP session/new missing sessionId")
                )
            }
            return sessionID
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
        _ sessionID: String,
        on daemon: ACPDaemonSession,
        model: String,
        effort: String?
    ) async throws {
        if !model.isEmpty {
            _ = try await request(
                daemon: daemon,
                method: "session/set_config_option",
                params: ["sessionId": sessionID, "configId": "model", "value": model],
                timeout: Self.requestTimeout,
                mapError: { classifyGitHubCopilotError(message: $0) }
            )
        }
        if let effort, !effort.isEmpty {
            _ = try await request(
                daemon: daemon,
                method: "session/set_config_option",
                params: ["sessionId": sessionID, "configId": "reasoning_effort", "value": effort],
                timeout: Self.requestTimeout,
                mapError: { classifyGitHubCopilotError(message: $0) }
            )
        }
    }

    private func executePrompt(
        _ prompt: String,
        sessionID: String,
        on daemon: ACPDaemonSession,
        state: ACPActiveSession
    ) async throws
        -> [String: Any] {
        let promptResult: [String: Any]
        do {
            promptResult = try await withTaskCancellationHandler {
                try await request(
                    daemon: daemon,
                    method: "session/prompt",
                    params: [
                        "sessionId": sessionID,
                        "prompt": [["type": "text", "text": prompt]],
                    ],
                    timeout: Self.promptTimeout,
                    assignRequestID: { state.promptRequestID = $0 },
                    mapError: { classifyGitHubCopilotError(message: $0) }
                )
            } onCancel: { [weak self] in
                Task { await self?.cancelSession(sessionID, on: daemon.process.identifier) }
            }
        } catch let error as GitHubCopilotError {
            throw error
        } catch {
            if state.unexpectedToolUse {
                throw GitHubCopilotError.unexpectedToolUse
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

    private func ensureSession(
        fingerprint: ACPLaunchFingerprint,
        authData: Data?,
        environment: [String: String]
    ) async throws
        -> ACPDaemonSession {
        if let existing = daemon {
            if existing.fingerprint != fingerprint {
                guard existing.activeSessions.isEmpty, existing.readiness.isEmpty else {
                    throw GitHubCopilotACPFallbackError(
                        underlying: GitHubCopilotError.cliError(message: "Active ACP daemon uses different config")
                    )
                }
                stopDaemon(error: CancellationError())
            } else if existing.retired {
                throw GitHubCopilotACPFallbackError(
                    underlying: GitHubCopilotError.cliError(message: "ACP daemon is retiring")
                )
            } else if existing.initialized {
                return existing
            } else {
                try await withCheckedThrowingContinuation { continuation in
                    existing.readiness.append(continuation)
                }
                guard let ready = daemon, ready.initialized, !ready.retired, ready.fingerprint == fingerprint else {
                    throw GitHubCopilotACPFallbackError(
                        underlying: GitHubCopilotError.cliError(message: "ACP session failed to initialize")
                    )
                }
                return ready
            }
        }

        let sandbox = try GitHubCopilotRunner.makeSandboxDirectory()
        do {
            try writeAuthConfig(authData, to: sandbox)
            let newDaemon = try launchDaemon(fingerprint: fingerprint, sandbox: sandbox, environment: environment)
            return try await initializeDaemon(newDaemon)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GitHubCopilotError {
            if case .notLoggedIn = error { throw error }
            if case .quotaExceeded = error { throw error }
            throw GitHubCopilotACPFallbackError(underlying: error)
        } catch let error as GitHubCopilotACPFallbackError {
            throw error
        } catch {
            throw GitHubCopilotACPFallbackError(underlying: error)
        }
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
    ) throws
        -> ACPDaemonSession {
        let process = CLIJSONLProcess(queueLabel: "com.easydict.copilot-acp-io")
        let newDaemon = ACPDaemonSession(fingerprint: fingerprint, process: process, sandbox: sandbox)
        daemon = newDaemon
        terminationGuard.register(process: process, sandbox: sandbox)
        let messageTask = Task { [weak self, weak newDaemon] in
            guard let newDaemon else { return }
            for await data in newDaemon.messages.stream {
                guard !Task.isCancelled else { return }
                await self?.receive(data, from: newDaemon.process.identifier)
            }
        }
        newDaemon.messageTask = messageTask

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
            try process.start(
                configure: { child in
                    child.executableURL = URL(fileURLWithPath: fingerprint.binaryPath)
                    child.arguments = arguments
                    child.environment = processEnv
                    child.currentDirectoryURL = sandbox.workingDirectory
                },
                messageReceived: { [weak newDaemon] data in
                    newDaemon?.messages.continuation.yield(data)
                },
                terminated: { [weak self, weak newDaemon, messageTask] stderr in
                    guard let newDaemon else { return }
                    newDaemon.messages.continuation.finish()
                    Task {
                        await messageTask.value
                        await self?.processTerminated(newDaemon.process.identifier, stderr: stderr)
                    }
                }
            )
            return newDaemon
        } catch {
            failDaemon(newDaemon, error: error, terminate: true)
            throw error
        }
    }

    private func initializeDaemon(_ newDaemon: ACPDaemonSession) async throws -> ACPDaemonSession {
        do {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? "unknown"
            let initResult = try await request(
                daemon: newDaemon,
                method: "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientCapabilities": [String: Any](),
                    "clientInfo": ["name": "easydict", "version": version],
                ],
                timeout: Self.requestTimeout
            )
            guard daemon === newDaemon else { throw CancellationError() }
            let sessionCapabilities = (initResult["agentCapabilities"] as? [String: Any])?[
                "sessionCapabilities"
            ] as? [String: Any]
            newDaemon.supportsSessionClose = sessionCapabilities?["close"] != nil
            newDaemon.initialized = true
            let waiters = newDaemon.readiness
            newDaemon.readiness.removeAll()
            waiters.forEach { $0.resume() }
            return newDaemon
        } catch {
            failDaemon(newDaemon, error: error, terminate: true)
            throw error
        }
    }

    private func request(
        daemon: ACPDaemonSession,
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        assignRequestID: ((Int) -> ())? = nil,
        mapError: @escaping @Sendable (String) -> Error = { GitHubCopilotError.cliError(message: $0) }
    ) async throws
        -> [String: Any] {
        try Task.checkCancellation()
        guard self.daemon === daemon else {
            throw GitHubCopilotACPFallbackError(
                underlying: GitHubCopilotError.cliError(message: "ACP daemon is not running")
            )
        }
        let identifier = nextRequestID
        nextRequestID &+= 1
        assignRequestID?(identifier)
        return try await withCheckedThrowingContinuation { continuation in
            let daemonID = daemon.identifier
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                await self?.requestTimedOut(identifier, daemonID: daemonID)
            }
            pendingRequests[identifier] = ACPPendingRequest(
                sessionID: daemonID,
                continuation: continuation,
                timeoutTask: timeoutTask,
                mapError: mapError
            )
            do {
                try daemon.process.send(
                    ["jsonrpc": "2.0", "id": identifier, "method": method, "params": params],
                    options: []
                )
            } catch {
                pendingRequests.removeValue(forKey: identifier)?.timeoutTask.cancel()
                continuation.resume(throwing: error)
                failDaemon(daemon, error: error, terminate: true)
            }
        }
    }

    private func sendWithoutWaiting(process: CLIJSONLProcess, method: String, params: [String: Any]) {
        let identifier = nextRequestID
        nextRequestID &+= 1
        try? process.send(
            ["jsonrpc": "2.0", "id": identifier, "method": method, "params": params],
            options: []
        )
    }

    private func cancelSession(_ sessionID: String, on processIdentifier: UUID) {
        guard let daemon, daemon.process.identifier == processIdentifier else { return }
        try? daemon.process.send(
            ["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionID]],
            options: []
        )
        guard let active = daemon.activeSessions[sessionID],
              let requestID = active.promptRequestID,
              active.cancelFallbackTask == nil
        else { return }
        let daemonID = daemon.identifier
        active.cancelFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.cancelPendingPromptIfUnanswered(requestID, daemonID: daemonID)
        }
    }

    private func cancelPendingPromptIfUnanswered(_ requestID: Int, daemonID: UUID) {
        guard let daemon, daemon.identifier == daemonID,
              let pending = pendingRequests[requestID],
              pending.sessionID == daemonID
        else { return }
        pendingRequests.removeValue(forKey: requestID)
        pending.timeoutTask.cancel()
        pending.continuation.resume(throwing: CancellationError())
    }

    private func receive(_ data: Data, from processIdentifier: UUID) {
        guard let daemon, daemon.process.identifier == processIdentifier,
              let message = GitHubCopilotACPParser.parseMessage(data)
        else { return }

        switch message {
        case let .response(id, result, errorMessage):
            guard let pending = pendingRequests.removeValue(forKey: id) else { return }
            pending.timeoutTask.cancel()
            guard pending.sessionID == daemon.identifier else {
                pending.continuation.resume(throwing: CancellationError())
                return
            }
            if let errorMessage {
                pending.continuation.resume(throwing: pending.mapError(errorMessage))
            } else {
                pending.continuation.resume(returning: result ?? [:])
            }

        case let .serverRequest(id, _, sessionID):
            // Refusing permissions guarantees the CLI never blocks waiting for approval.
            try? daemon.process.send(
                [
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": ["code": -32601, "message": "Tool permissions are disabled"],
                ],
                options: []
            )
            if let sessionID, let active = daemon.activeSessions[sessionID] {
                active.unexpectedToolUse = true
                cancelSession(sessionID, on: processIdentifier)
            }

        case let .sessionTextDelta(sessionID, delta):
            guard let active = daemon.activeSessions[sessionID] else { return }
            active.didYieldText = true
            active.logger?.appendStdout(delta)
            active.onDelta(delta)

        case let .sessionUnexpectedToolUse(sessionID):
            guard let active = daemon.activeSessions[sessionID] else { return }
            active.unexpectedToolUse = true
            cancelSession(sessionID, on: processIdentifier)

        case .ignored:
            break
        }
    }

    private func requestTimedOut(_ identifier: Int, daemonID: UUID) {
        guard let pending = pendingRequests[identifier],
              pending.sessionID == daemonID,
              let daemon, daemon.identifier == daemonID
        else { return }
        pendingRequests.removeValue(forKey: identifier)
        pending.continuation.resume(throwing: URLError(.timedOut))
        failDaemon(daemon, error: URLError(.timedOut), terminate: true)
    }

    private func stopDaemon(error: Error) {
        guard let daemon else { return }
        failDaemon(daemon, error: error, terminate: true)
    }

    private func failDaemon(_ failed: ACPDaemonSession, error: Error, terminate: Bool) {
        guard daemon === failed else { return }
        daemon = nil
        idleTask?.cancel()
        idleTask = nil

        failed.messages.continuation.finish()
        failed.messageTask?.cancel()
        failed.messageTask = nil

        let pending = Array(pendingRequests.filter { $0.value.sessionID == failed.identifier })
        for (identifier, item) in pending {
            pendingRequests.removeValue(forKey: identifier)
            item.timeoutTask.cancel()
            item.continuation.resume(throwing: error)
        }

        let waiters = failed.readiness
        failed.readiness.removeAll()
        waiters.forEach { $0.resume(throwing: error) }

        failed.activeSessions.removeAll()
        if terminate { failed.process.terminate() }
        GitHubCopilotRunner.removeSandbox(failed.sandbox)
        terminationGuard.clear(sandbox: failed.sandbox)
    }

    private func processTerminated(_ identifier: UUID, stderr: Data) {
        guard let daemon, daemon.process.identifier == identifier else { return }
        let message = CLIErrorMatching.cleanedStderr(String(data: stderr, encoding: .utf8) ?? "")
        let error: Error = message.isEmpty
            ? GitHubCopilotError.cliError(message: String(localized: "service.github_copilot.cli_error.unknown"))
            : classifyGitHubCopilotError(message: message)
        failDaemon(daemon, error: error, terminate: false)
    }

    private func scheduleIdleShutdown() {
        guard let daemon, daemon.activeSessions.isEmpty, !daemon.retired else { return }
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleTimeout))
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle()
        }
    }

    private func stopIfIdle() {
        guard let daemon, daemon.activeSessions.isEmpty else { return }
        stopDaemon(error: CancellationError())
    }
}
