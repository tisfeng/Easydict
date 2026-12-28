//
//  CLIJSONRPC.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/11.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIJSONRPCError

/// Shared RPC errors produced by `CLIJSONRPCConnection`.
enum CLIJSONRPCError: Error, Equatable {
    case notConnected
    case timeout
    case remoteError(code: Int?, message: String)
    case invalidResponse
}

// MARK: - CLIJSONRPCMessage

/// Non-response JSON-RPC messages delivered by `CLIJSONRPCConnection`.
enum CLIJSONRPCMessage: @unchecked Sendable {
    case serverRequest(id: Any, method: String, params: [String: Any])
    case notification(method: String, params: [String: Any])
    case malformed
}

// MARK: - CLIJSONRPCTerminationGuard

private final class CLIJSONRPCTerminationGuard: @unchecked Sendable {
    // MARK: Internal

    func register(process: CLIJSONLProcess, cleanup: (@Sendable () -> ())? = nil) {
        lock.withLock {
            currentProcess = process
            currentCleanup = cleanup
        }
    }

    func clear(processID: UUID? = nil) {
        lock.withLock {
            if let processID, currentProcess?.identifier != processID { return }
            currentProcess = nil
            currentCleanup = nil
        }
    }

    func terminateSynchronously() {
        let (process, cleanup) = lock.withLock { () -> (CLIJSONLProcess?, (@Sendable () -> ())?) in
            let captured = (currentProcess, currentCleanup)
            currentProcess = nil
            currentCleanup = nil
            return captured
        }
        process?.terminate()
        cleanup?()
    }

    // MARK: Private

    private let lock = NSLock()
    private var currentProcess: CLIJSONLProcess?
    private var currentCleanup: (@Sendable () -> ())?
}

// MARK: - CLIJSONRPCConnection

/// Shared actor managing one persistent JSON-RPC over JSONL stdio session.
actor CLIJSONRPCConnection {
    // MARK: Lifecycle

    init(queueLabel: String, includeJSONRPCVersion: Bool) {
        self.queueLabel = queueLabel
        self.includeJSONRPCVersion = includeJSONRPCVersion
    }

    // MARK: Internal

    @discardableResult
    func connect(
        configure: (Process) throws -> (),
        onSyncTerminate: (@Sendable () -> ())? = nil,
        mapTerminationError: (@Sendable (Data) -> Error)? = nil,
        onMessage: @escaping @Sendable (UUID, CLIJSONRPCMessage) async -> (),
        onTerminated: @escaping @Sendable (UUID, Data) async -> ()
    ) throws
        -> UUID {
        close(error: CancellationError(), terminate: true)

        var capturedContinuation: AsyncStream<Data>.Continuation?
        let stream = AsyncStream<Data> { capturedContinuation = $0 }
        let continuation = capturedContinuation!

        let process = CLIJSONLProcess(queueLabel: queueLabel)
        let sessionID = process.identifier
        let newSession = Session(
            id: sessionID,
            process: process,
            continuation: continuation,
            mapTerminationError: mapTerminationError,
            onMessage: onMessage,
            onTerminated: onTerminated
        )
        session = newSession
        terminationGuard.register(process: process, cleanup: onSyncTerminate)

        newSession.messageTask = Task { [weak self] in
            for await data in stream {
                guard !Task.isCancelled else { return }
                await self?.handleRawMessage(data, sessionID: sessionID)
            }
        }

        do {
            try process.start(
                configure: configure,
                messageReceived: { continuation.yield($0) },
                terminated: { [weak self, messageTask = newSession.messageTask] stderr, _ in
                    continuation.finish()
                    Task {
                        await messageTask?.value
                        await self?.handleProcessTermination(sessionID: sessionID, stderr: stderr)
                    }
                }
            )
            return sessionID
        } catch {
            close(sessionID: sessionID, error: error, terminate: true)
            throw error
        }
    }

    func sendRequest(
        sessionID: UUID? = nil,
        method: String,
        params: [String: Any] = [:],
        tag: UUID? = nil,
        timeout: TimeInterval = 30,
        closeOnTimeout: Bool = true,
        onRequestID: ((Int) -> ())? = nil
    ) async throws
        -> [String: Any] {
        try Task.checkCancellation()
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }

        let identifier = nextRequestID
        nextRequestID &+= 1
        onRequestID?(identifier)

        return try await withCheckedThrowingContinuation { continuation in
            let currentSessionID = session.id
            let timeoutTask: Task<(), Never>? = timeout > 0 ? Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                await self?.timeoutRequest(identifier, sessionID: currentSessionID)
            } : nil

            pendingResponses[identifier] = PendingResponse(
                sessionID: currentSessionID,
                tag: tag,
                closeOnTimeout: closeOnTimeout,
                continuation: continuation,
                timeoutTask: timeoutTask
            )

            var payload: [String: Any] = ["id": identifier, "method": method, "params": params]
            if includeJSONRPCVersion { payload["jsonrpc"] = "2.0" }

            do {
                try session.process.send(payload)
            } catch {
                if let removed = pendingResponses.removeValue(forKey: identifier) {
                    removed.timeoutTask?.cancel()
                    removed.continuation.resume(throwing: error)
                }
                close(sessionID: currentSessionID, error: error, terminate: true, notifyTerminated: true)
            }
        }
    }

    func sendNotification(sessionID: UUID? = nil, method: String, params: [String: Any]? = nil) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        var payload: [String: Any] = ["method": method]
        if let params { payload["params"] = params }
        if includeJSONRPCVersion { payload["jsonrpc"] = "2.0" }
        try session.process.send(payload)
    }

    func sendUnawaitedRequest(sessionID: UUID? = nil, method: String, params: [String: Any] = [:]) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        let identifier = nextRequestID
        nextRequestID &+= 1
        var payload: [String: Any] = ["id": identifier, "method": method, "params": params]
        if includeJSONRPCVersion { payload["jsonrpc"] = "2.0" }
        try session.process.send(payload)
    }

    func sendResultResponse(sessionID: UUID? = nil, id: Any, result: [String: Any]) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        var payload: [String: Any] = ["id": id, "result": result]
        if includeJSONRPCVersion { payload["jsonrpc"] = "2.0" }
        try session.process.send(payload)
    }

    func sendErrorResponse(sessionID: UUID? = nil, id: Any, code: Int, message: String) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        var payload: [String: Any] = ["id": id, "error": ["code": code, "message": message]]
        if includeJSONRPCVersion { payload["jsonrpc"] = "2.0" }
        try session.process.send(payload)
    }

    func cancelRequest(_ requestID: Int, error: Error = CancellationError()) {
        guard let pending = pendingResponses.removeValue(forKey: requestID) else { return }
        pending.timeoutTask?.cancel()
        pending.continuation.resume(throwing: error)
    }

    func cancelRequests(tag: UUID, error: Error = CancellationError()) {
        for (identifier, pending) in pendingResponses where pending.tag == tag {
            pendingResponses.removeValue(forKey: identifier)
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    func close(
        sessionID: UUID? = nil,
        error: Error = CancellationError(),
        terminate: Bool = true,
        notifyTerminated: Bool = false
    ) {
        _ = detachSession(sessionID: sessionID, error: error, terminate: terminate, notifyTerminated: notifyTerminated)
    }

    func closeAndWait(sessionID: UUID? = nil, error: Error = CancellationError(), terminate: Bool = true) async {
        let process = detachSession(sessionID: sessionID, error: error, terminate: false, notifyTerminated: false)
        if terminate, let process {
            await Task.detached(priority: .utility) { process.terminateAndWait() }.value
        }
    }

    nonisolated func terminateSynchronously() {
        terminationGuard.terminateSynchronously()
    }

    // MARK: Private

    private struct PendingResponse {
        let sessionID: UUID
        let tag: UUID?
        let closeOnTimeout: Bool
        let continuation: CheckedContinuation<[String: Any], Error>
        let timeoutTask: Task<(), Never>?
    }

    private final class Session {
        // MARK: Lifecycle

        init(
            id: UUID,
            process: CLIJSONLProcess,
            continuation: AsyncStream<Data>.Continuation,
            mapTerminationError: (@Sendable (Data) -> Error)?,
            onMessage: @escaping @Sendable (UUID, CLIJSONRPCMessage) async -> (),
            onTerminated: @escaping @Sendable (UUID, Data) async -> ()
        ) {
            self.id = id
            self.process = process
            self.continuation = continuation
            self.mapTerminationError = mapTerminationError
            self.onMessage = onMessage
            self.onTerminated = onTerminated
        }

        // MARK: Internal

        let id: UUID
        let process: CLIJSONLProcess
        let continuation: AsyncStream<Data>.Continuation
        let mapTerminationError: (@Sendable (Data) -> Error)?
        let onMessage: @Sendable (UUID, CLIJSONRPCMessage) async -> ()
        let onTerminated: @Sendable (UUID, Data) async -> ()
        var didNotifyTermination = false
        var messageTask: Task<(), Never>?
    }

    private let queueLabel: String
    private let includeJSONRPCVersion: Bool
    private let terminationGuard = CLIJSONRPCTerminationGuard()

    private var session: Session?
    private var nextRequestID = 1
    private var pendingResponses: [Int: PendingResponse] = [:]

    private static func integerID(_ rawID: Any) -> Int? {
        if let number = rawID as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number) {
            return number.intValue
        }
        return nil
    }

    private func detachSession(
        sessionID: UUID?,
        error: Error,
        terminate: Bool,
        notifyTerminated: Bool
    )
        -> CLIJSONLProcess? {
        guard let session, sessionID == nil || session.id == sessionID else { return nil }
        self.session = nil
        terminationGuard.clear(processID: session.id)

        session.continuation.finish()
        session.messageTask?.cancel()
        session.messageTask = nil

        for (identifier, pending) in pendingResponses where pending.sessionID == session.id {
            pendingResponses.removeValue(forKey: identifier)
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }

        if terminate {
            session.process.terminate()
        }

        if notifyTerminated, !session.didNotifyTermination {
            session.didNotifyTermination = true
            let callback = session.onTerminated
            let closedID = session.id
            Task { await callback(closedID, Data()) }
        }
        return session.process
    }

    private func handleRawMessage(_ data: Data, sessionID: UUID) async {
        guard let session, session.id == sessionID else { return }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            await session.onMessage(sessionID, .malformed)
            return
        }

        let method = object["method"] as? String
        if let rawID = object["id"] {
            if let method {
                await session.onMessage(
                    sessionID,
                    .serverRequest(id: rawID, method: method, params: object["params"] as? [String: Any] ?? [:])
                )
                return
            }

            if let responseID = Self.integerID(rawID),
               let pending = pendingResponses.removeValue(forKey: responseID) {
                pending.timeoutTask?.cancel()
                guard pending.sessionID == sessionID else {
                    pending.continuation.resume(throwing: CLIJSONRPCError.invalidResponse)
                    return
                }
                if let error = object["error"] as? [String: Any] {
                    let code = (error["code"] as? NSNumber)?.intValue
                    let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    pending.continuation.resume(throwing: CLIJSONRPCError.remoteError(code: code, message: message))
                } else if let result = object["result"] as? [String: Any] {
                    pending.continuation.resume(returning: result)
                } else if object["result"] is NSNull {
                    pending.continuation.resume(returning: [:])
                } else {
                    pending.continuation.resume(throwing: CLIJSONRPCError.invalidResponse)
                }
                return
            }
        }

        if let method {
            await session.onMessage(
                sessionID,
                .notification(method: method, params: object["params"] as? [String: Any] ?? [:])
            )
        }
    }

    private func timeoutRequest(_ identifier: Int, sessionID: UUID) {
        guard let pending = pendingResponses[identifier],
              pending.sessionID == sessionID,
              let session, session.id == sessionID
        else { return }
        pendingResponses.removeValue(forKey: identifier)
        pending.continuation.resume(throwing: CLIJSONRPCError.timeout)
        if pending.closeOnTimeout {
            close(sessionID: sessionID, error: CLIJSONRPCError.timeout, terminate: true, notifyTerminated: true)
        }
    }

    private func handleProcessTermination(sessionID: UUID, stderr: Data) async {
        guard let session, session.id == sessionID else { return }
        session.didNotifyTermination = true
        let onTerminated = session.onTerminated
        let closeError = session.mapTerminationError?(stderr) ?? CLIJSONRPCError.notConnected
        close(sessionID: sessionID, error: closeError, terminate: false, notifyTerminated: false)
        await onTerminated(sessionID, stderr)
    }
}
