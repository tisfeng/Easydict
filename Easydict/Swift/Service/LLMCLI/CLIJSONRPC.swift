//
//  CLIJSONRPC.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - CLIJSONLProcessError

/// Transport-level failures thrown by `CLIJSONLProcess`.
enum CLIJSONLProcessError: Error {
    case notRunning
}

// MARK: - CLIStreamingResult

/// Terminal summary produced after a streaming subprocess exits and both pipes finish draining.
struct CLIStreamingResult: Sendable {
    let exitCode: Int
    let stderr: String
    let wasCancelled: Bool
}

// MARK: - CLIJSONLProcess

/// Owns one subprocess speaking newline-delimited data/JSON over stdio, plus one-shot helpers.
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

    var isTerminatedState: Bool {
        stateLock.withLock { isTerminated }
    }

    /// Runs a CLI command and streams complete UTF-8 stdout lines until exit and EOF.
    static func runStreaming(
        configure: @escaping @Sendable (Process) throws -> (),
        onLine: @escaping @Sendable (String) -> ()
    ) async throws
        -> CLIStreamingResult {
        try Task.checkCancellation()
        let process = CLIJSONLProcess(queueLabel: "com.easydict.cli-stream-io")

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = StreamingBox(continuation: continuation)
                do {
                    try process.start(
                        useNullStdin: true,
                        configure: configure,
                        messageReceived: { data in
                            if let line = String(data: data, encoding: .utf8), !line.isEmpty {
                                onLine(line)
                            }
                        },
                        terminated: { [weak process] stderrData, exitCode in
                            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                            box.finish(result: .success(CLIStreamingResult(
                                exitCode: exitCode,
                                stderr: stderr,
                                wasCancelled: process?.isTerminatedState ?? false
                            )))
                        }
                    )
                } catch {
                    process.terminate()
                    box.finish(result: .failure(error))
                }
            }
        } onCancel: {
            process.terminate()
        }
    }

    /// Runs a quick command in memory and captures stdout (plus stderr when `combineStderr`) up to `timeout` seconds.
    static func runCaptureData(
        timeout: TimeInterval = 10,
        combineStderr: Bool = true,
        configure: (Process) throws -> ()
    ) throws
        -> (exitCode: Int, data: Data) {
        let child = Process()
        let pipe = Pipe()
        try configure(child)
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = combineStderr ? pipe : FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        do {
            try child.run()
        } catch {
            child.terminationHandler = nil
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            throw error
        }
        try? pipe.fileHandleForWriting.close()

        let readFD = pipe.fileHandleForReading.fileDescriptor
        defer { try? pipe.fileHandleForReading.close() }

        let maximumCaptureSize = 2 * 1024 * 1024
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var processExited = false
        var idleAfterExitStart: TimeInterval?

        while true {
            if !processExited, exited.wait(timeout: .now()) == .success {
                processExited = true
            }
            let remainingSeconds = deadline - ProcessInfo.processInfo.systemUptime
            if remainingSeconds <= 0 {
                break
            }
            let pollMs = Int32(min(max(1, Int(remainingSeconds * 1000)), 100))
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, pollMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                if processExited {
                    let now = ProcessInfo.processInfo.systemUptime
                    if let start = idleAfterExitStart {
                        if now - start >= 0.1 { break }
                    } else {
                        idleAfterExitStart = now
                    }
                }
                continue
            }
            idleAfterExitStart = nil
            let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            let appendCount = min(count, max(0, maximumCaptureSize - data.count))
            if appendCount > 0 {
                data.append(contentsOf: buffer.prefix(appendCount))
            }
            if data.count >= maximumCaptureSize { break }
        }

        if !processExited {
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            if remaining == 0 || exited.wait(timeout: .now() + remaining) == .timedOut {
                if child.isRunning { child.terminate() }
                if exited.wait(timeout: .now() + 1) == .timedOut, child.isRunning {
                    kill(child.processIdentifier, SIGKILL)
                }
                throw URLError(.timedOut)
            }
        }
        return (Int(child.terminationStatus), data)
    }

    /// Runs a quick command in memory and captures combined UTF-8 stdout/stderr up to `timeout` seconds.
    static func runCapture(
        timeout: TimeInterval = 10,
        configure: (Process) throws -> ()
    ) throws
        -> (exitCode: Int, output: String) {
        let result = try runCaptureData(timeout: timeout, combineStderr: true, configure: configure)
        return (result.exitCode, String(data: result.data, encoding: .utf8) ?? "")
    }

    /// Starts the subprocess after letting `configure` set its executable, arguments, and environment.
    func start(
        useNullStdin: Bool = false,
        configure: (Process) throws -> (),
        messageReceived: @escaping @Sendable (Data) -> (),
        terminated: @escaping @Sendable (Data, Int) -> ()
    ) throws {
        let context = Context(useNullStdin: useNullStdin)
        let process = Process()
        do {
            try configure(process)
            if let stdinPipe = context.stdinPipe {
                process.standardInput = stdinPipe
                _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            process.standardOutput = context.stdoutPipe
            process.standardError = context.stderrPipe

            try stateLock.withLock {
                guard !isTerminated, self.process == nil else { throw CLIJSONLProcessError.notRunning }
                self.process = process
            }

            self.messageReceived = messageReceived
            terminationReceived = terminated
            self.context = context

            context.stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self, context] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self?.ioQueue.async { context.stdoutEOF = true }
                    return
                }
                self?.ioQueue.async { [weak self] in self?.appendStdout(data) }
            }
            context.stderrPipe.fileHandleForReading.readabilityHandler = { [weak self, context] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    self?.ioQueue.async { context.stderrEOF = true }
                    return
                }
                self?.ioQueue.async { [weak self] in self?.appendStderr(data) }
            }
            process.terminationHandler = { [weak self] terminatedProcess in
                self?.finish(terminatedProcess)
            }

            try process.run()
            if stateLock.withLock({ isTerminated }) {
                stateLock.withLock { self.process = nil }
                process.terminate()
                throw CLIJSONLProcessError.notRunning
            }
            try? context.stdinPipe?.fileHandleForReading.close()
            try? context.stdoutPipe.fileHandleForWriting.close()
            try? context.stderrPipe.fileHandleForWriting.close()
        } catch {
            stateLock.withLock {
                if self.process === process { self.process = nil }
            }
            self.messageReceived = nil
            terminationReceived = nil
            self.context = nil
            context.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            context.stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            try? context.stdinPipe?.fileHandleForReading.close()
            try? context.stdinPipe?.fileHandleForWriting.close()
            try? context.stdoutPipe.fileHandleForReading.close()
            try? context.stdoutPipe.fileHandleForWriting.close()
            try? context.stderrPipe.fileHandleForReading.close()
            try? context.stderrPipe.fileHandleForWriting.close()
            throw error
        }
    }

    /// Serializes a JSON line synchronously and writes it asynchronously on `writeQueue`.
    func send(_ message: [String: Any]) throws {
        // Keep keys deterministically ordered so structured output emits `original` before `translation`.
        var data = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        data.append(0x0A)
        let activeProcess = try stateLock.withLock { () -> Process in
            guard let process, process.isRunning else {
                throw CLIJSONLProcessError.notRunning
            }
            return process
        }
        guard let stdinPipe = context?.stdinPipe else { throw CLIJSONLProcessError.notRunning }

        writeQueue.async { [weak self] in
            guard let self, stateLock.withLock({ self.process === activeProcess }) else { return }
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: data)
            } catch {
                terminate()
            }
        }
    }

    /// Stops the subprocess (`SIGTERM` escalating to `SIGKILL` after 2s) and closes stdin.
    func terminate() {
        let (currentProcess, currentContext) = beginTermination()
        if let currentProcess, currentProcess.isRunning {
            currentProcess.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if currentProcess.isRunning { kill(currentProcess.processIdentifier, SIGKILL) }
            }
        }
        closeStdin(currentContext)
    }

    /// Stops the subprocess and waits up to `timeout` seconds before escalating to `SIGKILL`.
    func terminateAndWait(timeout: TimeInterval = 2) {
        let (currentProcess, currentContext) = beginTermination()
        closeStdin(currentContext)
        guard let currentProcess, currentProcess.isRunning else { return }
        currentProcess.terminate()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while currentProcess.isRunning,
              ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard currentProcess.isRunning else { return }
        kill(currentProcess.processIdentifier, SIGKILL)
        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
        while currentProcess.isRunning,
              ProcessInfo.processInfo.systemUptime < killDeadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    // MARK: Private

    private final class StreamingBox: @unchecked Sendable {
        // MARK: Lifecycle

        init(continuation: CheckedContinuation<CLIStreamingResult, Error>) {
            self.continuation = continuation
        }

        // MARK: Internal

        func finish(result: Result<CLIStreamingResult, Error>) {
            let captured = lock.withLock { () -> CheckedContinuation<CLIStreamingResult, Error>? in
                defer { continuation = nil }
                return continuation
            }
            captured?.resume(with: result)
        }

        // MARK: Private

        private let lock = NSLock()
        private var continuation: CheckedContinuation<CLIStreamingResult, Error>?
    }

    private final class Context: @unchecked Sendable {
        // MARK: Lifecycle

        init(useNullStdin: Bool) {
            self.stdinPipe = useNullStdin ? nil : Pipe()
        }

        // MARK: Internal

        let stdinPipe: Pipe?
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var stdoutEOF = false
        var stderrEOF = false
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
    private var terminationReceived: (@Sendable (Data, Int) -> ())?

    private static func readRemainingBytes(from handle: FileHandle, timeout: TimeInterval = 0.2) -> Data {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let remainingMs = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            guard remainingMs > 0 else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { break }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    private func beginTermination() -> (Process?, Context?) {
        stateLock.withLock {
            isTerminated = true
            let current = process
            process = nil
            return (current, context)
        }
    }

    private func closeStdin(_ currentContext: Context?) {
        if let stdinPipe = currentContext?.stdinPipe {
            writeQueue.async {
                try? stdinPipe.fileHandleForWriting.close()
            }
        }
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
            var trimmed = context.stderrBuffer.suffix(maximumStderrSize)
            while let first = trimmed.first, (first & 0xC0) == 0x80 {
                trimmed = trimmed.dropFirst()
            }
            context.stderrBuffer = Data(trimmed)
        }
    }

    private func finish(_ terminatedProcess: Process) {
        guard let context else { return }
        context.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        context.stderrPipe.fileHandleForReading.readabilityHandler = nil
        let (stdoutAlreadyEOF, stderrAlreadyEOF) = ioQueue.sync { (context.stdoutEOF, context.stderrEOF) }
        let remainingStdout = stdoutAlreadyEOF ? Data() : Self
            .readRemainingBytes(from: context.stdoutPipe.fileHandleForReading)
        let remainingStderr = stderrAlreadyEOF ? Data() : Self
            .readRemainingBytes(from: context.stderrPipe.fileHandleForReading)
        try? context.stdoutPipe.fileHandleForReading.close()
        try? context.stderrPipe.fileHandleForReading.close()
        if let stdinPipe = context.stdinPipe {
            writeQueue.async {
                try? stdinPipe.fileHandleForWriting.close()
            }
        }
        let exitCode = Int(terminatedProcess.terminationStatus)
        ioQueue.async { [weak self] in
            guard let self else { return }
            if !remainingStdout.isEmpty { context.stdoutBuffer.append(remainingStdout) }
            drainStdout(context, includeRemainder: true)
            if !remainingStderr.isEmpty { appendStderr(remainingStderr) }
            stateLock.withLock {
                if self.process === terminatedProcess { self.process = nil }
            }
            let callback = terminationReceived
            terminationReceived = nil
            messageReceived = nil
            callback?(context.stderrBuffer, exitCode)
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
