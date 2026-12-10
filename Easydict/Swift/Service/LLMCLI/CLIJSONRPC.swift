//
//  CLIJSONRPC.swift
//  Easydict
//

import Darwin
import Foundation

// MARK: - CLIJSONLProcessError

/// Transport-level failures thrown by `CLIJSONLProcess`.
enum CLIJSONLProcessError: Error {
    case notRunning
}

// MARK: - CLIJSONLProcess

/// Owns one long-lived CLI subprocess speaking newline-delimited JSON over stdio.
///
/// Frames stdout lines, bounds stderr capture, and serializes non-blocking stdin writes
/// onto a dedicated write queue so large requests (e.g. base64 images) do not block callers.
final class CLIJSONLProcess: @unchecked Sendable {
    // MARK: Lifecycle

    init(queueLabel: String = "com.easydict.cli-jsonl-io") {
        self.ioQueue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.writeQueue = DispatchQueue(label: "\(queueLabel).write", qos: .userInitiated)
    }

    deinit {
        terminate()
    }

    // MARK: Internal

    let identifier = UUID()

    /// Starts the subprocess after letting `configure` set its executable, arguments, and environment.
    func start(
        configure: (Process) throws -> (),
        messageReceived: @escaping @Sendable (Data) -> (),
        terminated: @escaping @Sendable (Data) -> ()
    ) throws {
        let context = Context()
        let process = Process()
        try configure(process)
        process.standardInput = context.stdinPipe
        process.standardOutput = context.stdoutPipe
        process.standardError = context.stderrPipe
        _ = fcntl(context.stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        self.messageReceived = messageReceived
        terminationReceived = terminated
        self.context = context

        context.stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.ioQueue.async { [weak self] in self?.appendStdout(data) }
        }
        context.stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.ioQueue.async { [weak self] in self?.appendStderr(data) }
        }
        process.terminationHandler = { [weak self] terminatedProcess in
            self?.finish(terminatedProcess)
        }

        try stateLock.withLock {
            guard !isTerminated, self.process == nil else { throw CLIJSONLProcessError.notRunning }
            self.process = process
        }
        do {
            try process.run()
            if stateLock.withLock({ isTerminated }) {
                stateLock.withLock { self.process = nil }
                process.terminate()
                throw CLIJSONLProcessError.notRunning
            }
            // Close child-side ends in the parent so readers observe EOF reliably.
            try? context.stdinPipe.fileHandleForReading.close()
            try? context.stdoutPipe.fileHandleForWriting.close()
            try? context.stderrPipe.fileHandleForWriting.close()
        } catch {
            stateLock.withLock { self.process = nil }
            context.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            context.stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            try? context.stdinPipe.fileHandleForReading.close()
            try? context.stdinPipe.fileHandleForWriting.close()
            try? context.stdoutPipe.fileHandleForReading.close()
            try? context.stdoutPipe.fileHandleForWriting.close()
            try? context.stderrPipe.fileHandleForReading.close()
            try? context.stderrPipe.fileHandleForWriting.close()
            throw error
        }
    }

    /// Serializes a JSON line synchronously and writes it asynchronously on `writeQueue`.
    func send(
        _ message: [String: Any],
        options: JSONSerialization.WritingOptions = [.sortedKeys]
    ) throws {
        var data = try JSONSerialization.data(withJSONObject: message, options: options)
        data.append(0x0A)
        let activeProcess = try stateLock.withLock { () -> Process in
            guard let process, process.isRunning else {
                throw CLIJSONLProcessError.notRunning
            }
            return process
        }
        guard let context else { throw CLIJSONLProcessError.notRunning }

        writeQueue.async { [weak self] in
            guard let self else { return }
            let stillActive = stateLock.withLock { self.process === activeProcess }
            guard stillActive else { return }
            do {
                try context.stdinPipe.fileHandleForWriting.write(contentsOf: data)
            } catch {
                terminate()
            }
        }
    }

    /// Stops the subprocess (`SIGTERM` escalating to `SIGKILL` after 2s) and closes stdin.
    func terminate() {
        let (currentProcess, currentContext) = stateLock.withLock { () -> (Process?, Context?) in
            isTerminated = true
            let current = process
            process = nil
            return (current, context)
        }
        if let currentProcess, currentProcess.isRunning {
            currentProcess.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if currentProcess.isRunning {
                    kill(currentProcess.processIdentifier, SIGKILL)
                }
            }
        }
        if let currentContext {
            writeQueue.async {
                try? currentContext.stdinPipe.fileHandleForWriting.close()
            }
        }
    }

    // MARK: Private

    private final class Context: @unchecked Sendable {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
    }

    private let maximumLineSize = 20 * 1024 * 1024
    private let maximumStderrSize = 1024 * 1024
    private let stateLock = NSLock()
    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private var process: Process?
    private var context: Context?
    private var isTerminated = false
    private var messageReceived: (@Sendable (Data) -> ())?
    private var terminationReceived: (@Sendable (Data) -> ())?

    private static func readRemainingBytes(from handle: FileHandle, timeout: TimeInterval = 0.5) -> Data {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let remainingMs = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            guard remainingMs > 0 else { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                break
            }
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    private func appendStdout(_ data: Data) {
        guard let context else { return }
        context.stdoutBuffer.append(data)
        guard context.stdoutBuffer.count <= maximumLineSize else {
            terminate()
            return
        }
        drainStdout(context, includeRemainder: false)
    }

    private func drainStdout(_ context: Context, includeRemainder: Bool) {
        var readHead = context.stdoutBuffer.startIndex
        while let newline = context.stdoutBuffer[readHead...].firstIndex(of: 0x0A) {
            let line = Data(context.stdoutBuffer[readHead ..< newline])
            if !line.isEmpty { messageReceived?(line) }
            readHead = context.stdoutBuffer.index(after: newline)
        }
        context.stdoutBuffer = readHead < context.stdoutBuffer.endIndex
            ? Data(context.stdoutBuffer[readHead...])
            : Data()
        if includeRemainder, !context.stdoutBuffer.isEmpty {
            messageReceived?(context.stdoutBuffer)
            context.stdoutBuffer = Data()
        }
    }

    private func appendStderr(_ data: Data) {
        guard let context else { return }
        context.stderrBuffer.append(data)
        if context.stderrBuffer.count > maximumStderrSize {
            context.stderrBuffer = Data(context.stderrBuffer.suffix(maximumStderrSize))
        }
    }

    private func finish(_ terminatedProcess: Process) {
        guard let context else { return }
        context.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        context.stderrPipe.fileHandleForReading.readabilityHandler = nil
        ioQueue.sync {}
        let remainingStdout = Self.readRemainingBytes(from: context.stdoutPipe.fileHandleForReading)
        let remainingStderr = Self.readRemainingBytes(from: context.stderrPipe.fileHandleForReading)
        try? context.stdoutPipe.fileHandleForReading.close()
        try? context.stderrPipe.fileHandleForReading.close()
        writeQueue.async {
            try? context.stdinPipe.fileHandleForWriting.close()
        }
        ioQueue.async { [weak self] in
            guard let self else { return }
            if !remainingStdout.isEmpty { context.stdoutBuffer.append(remainingStdout) }
            drainStdout(context, includeRemainder: true)
            if !remainingStderr.isEmpty { appendStderr(remainingStderr) }
            stateLock.withLock {
                if self.process === terminatedProcess { self.process = nil }
            }
            terminationReceived?(context.stderrBuffer)
        }
    }
}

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

/// Thread-safe handle allowing synchronous process teardown during `NSApplication.willTerminate`.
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
///
/// Handles subprocess ownership, sequential request IDs, timeouts, response matching,
/// inbound notifications / server requests, and synchronous termination on app exit.
actor CLIJSONRPCConnection {
    // MARK: Lifecycle

    init(
        queueLabel: String,
        includeJSONRPCVersion: Bool,
        writingOptions: JSONSerialization.WritingOptions = [.sortedKeys]
    ) {
        self.queueLabel = queueLabel
        self.includeJSONRPCVersion = includeJSONRPCVersion
        self.writingOptions = writingOptions
    }

    // MARK: Internal

    var isConnected: Bool { session != nil }
    var activeSessionID: UUID? { session?.id }

    /// Launches a fresh subprocess session and begins forwarding inbound messages.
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
                terminated: { [weak self, messageTask = newSession.messageTask] stderr in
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

    /// Sends a JSON-RPC request and awaits its response, bounded by `timeout`.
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

            var payload: [String: Any] = [
                "id": identifier,
                "method": method,
                "params": params,
            ]
            if includeJSONRPCVersion {
                payload["jsonrpc"] = "2.0"
            }

            do {
                try session.process.send(payload, options: writingOptions)
            } catch {
                if let removed = pendingResponses.removeValue(forKey: identifier) {
                    removed.timeoutTask?.cancel()
                    removed.continuation.resume(throwing: error)
                }
                close(sessionID: currentSessionID, error: error, terminate: true, notifyTerminated: true)
            }
        }
    }

    /// Sends a fire-and-forget JSON-RPC notification (no `id`).
    func sendNotification(
        sessionID: UUID? = nil,
        method: String,
        params: [String: Any]? = nil
    ) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        var payload: [String: Any] = ["method": method]
        if let params {
            payload["params"] = params
        }
        if includeJSONRPCVersion {
            payload["jsonrpc"] = "2.0"
        }
        try session.process.send(payload, options: writingOptions)
    }

    /// Sends a fire-and-forget JSON-RPC request without waiting for a response.
    func sendUnawaitedRequest(
        sessionID: UUID? = nil,
        method: String,
        params: [String: Any] = [:]
    ) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        let identifier = nextRequestID
        nextRequestID &+= 1
        var payload: [String: Any] = [
            "id": identifier,
            "method": method,
            "params": params,
        ]
        if includeJSONRPCVersion {
            payload["jsonrpc"] = "2.0"
        }
        try session.process.send(payload, options: writingOptions)
    }

    /// Sends a JSON-RPC error response to a server-initiated request.
    func sendErrorResponse(
        sessionID: UUID? = nil,
        id: Any,
        code: Int,
        message: String
    ) throws {
        guard let session, sessionID == nil || session.id == sessionID else {
            throw CLIJSONRPCError.notConnected
        }
        var payload: [String: Any] = [
            "id": id,
            "error": ["code": code, "message": message],
        ]
        if includeJSONRPCVersion {
            payload["jsonrpc"] = "2.0"
        }
        try session.process.send(payload, options: writingOptions)
    }

    /// Cancels one pending request locally without shutting down the session.
    func cancelRequest(_ requestID: Int, error: Error = CancellationError()) {
        guard let pending = pendingResponses.removeValue(forKey: requestID) else { return }
        pending.timeoutTask?.cancel()
        pending.continuation.resume(throwing: error)
    }

    /// Cancels all pending requests associated with `tag` without shutting down the session.
    func cancelRequests(tag: UUID, error: Error = CancellationError()) {
        let matches = pendingResponses.filter { $0.value.tag == tag }
        for (identifier, pending) in matches {
            pendingResponses.removeValue(forKey: identifier)
            pending.timeoutTask?.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    /// Closes the current session (or a matching `sessionID`) and fails all its pending requests.
    func close(
        sessionID: UUID? = nil,
        error: Error = CancellationError(),
        terminate: Bool = true,
        notifyTerminated: Bool = false
    ) {
        guard let session, sessionID == nil || session.id == sessionID else { return }
        self.session = nil
        terminationGuard.clear(processID: session.id)

        session.continuation.finish()
        session.messageTask?.cancel()
        session.messageTask = nil

        let matching = pendingResponses.filter { $0.value.sessionID == session.id }
        for (identifier, pending) in matching {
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
    }

    /// Synchronously stops any active subprocess without waiting on the actor executor.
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
    private let writingOptions: JSONSerialization.WritingOptions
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
                    .serverRequest(
                        id: rawID,
                        method: method,
                        params: object["params"] as? [String: Any] ?? [:]
                    )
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
                    let message = (error["message"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
