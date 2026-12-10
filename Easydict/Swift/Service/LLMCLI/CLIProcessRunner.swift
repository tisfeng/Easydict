//
//  CLIProcessRunner.swift
//  Easydict
//

import Darwin
import Foundation

// MARK: - CLIInvocation

/// Parameters required to spawn one non-interactive CLI subprocess.
struct CLIInvocation: Sendable {
    // MARK: Lifecycle

    init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL,
        stdinData: Data? = nil,
        maxStderrBytes: Int = 1_048_576
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.workingDirectoryURL = workingDirectoryURL
        self.stdinData = stdinData
        self.maxStderrBytes = maxStderrBytes
    }

    // MARK: Internal

    let executableURL: URL
    let arguments: [String]
    let environment: [String: String]
    let workingDirectoryURL: URL
    let stdinData: Data?
    let maxStderrBytes: Int
}

// MARK: - CLIStreamDirective

/// Controls how `CLIProcessRunner` proceeds after delivering one stdout line.
enum CLIStreamDirective: Sendable {
    case continueReading
    case abort(Error)
}

// MARK: - CLIProcessResult

/// Terminal summary produced after the subprocess exits and both output pipes reach EOF.
struct CLIProcessResult: Sendable {
    let exitCode: Int
    let wasCancelled: Bool
    let stderr: String
    let duration: TimeInterval
    let readError: Error?
    let abortError: Error?

    static func cancelled(duration: TimeInterval = 0) -> CLIProcessResult {
        CLIProcessResult(
            exitCode: 0,
            wasCancelled: true,
            stderr: "",
            duration: duration,
            readError: nil,
            abortError: nil
        )
    }
}

// MARK: - CLILineBuffer

/// Splits raw stdout byte chunks on `0x0A` while preserving multi-byte UTF-8 sequences across reads.
struct CLILineBuffer: Sendable {
    // MARK: Internal

    /// Appends `data` and returns all complete non-empty UTF-8 lines terminated by `\n`.
    mutating func append(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)

        var lines: [String] = []
        var readHead = buffer.startIndex
        while let newlineIndex = buffer[readHead...].firstIndex(of: 0x0A) {
            let lineData = buffer[readHead ..< newlineIndex]
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                lines.append(line)
            }
            readHead = buffer.index(after: newlineIndex)
        }

        buffer = readHead < buffer.endIndex ? Data(buffer[readHead...]) : Data()
        return lines
    }

    /// Decodes and clears any trailing bytes remaining at EOF when stdout lacks a final newline.
    mutating func flushRemainder() -> String? {
        guard !buffer.isEmpty else { return nil }
        defer { buffer = Data() }
        guard let line = String(data: buffer, encoding: .utf8), !line.isEmpty else {
            return nil
        }
        return line
    }

    // MARK: Private

    private var buffer = Data()
}

// MARK: - CLIErrorMatching

/// Shared stderr normalization helpers for local CLI error parsing.
enum CLIErrorMatching {
    /// Removes noisy macOS runtime lines from stderr and trims surrounding whitespace.
    static func cleanedStderr(_ stderr: String, ignoringSubstrings: [String] = []) -> String {
        let ignored = ["MallocStackLogging"] + ignoringSubstrings
        return stderr
            .components(separatedBy: "\n")
            .filter { line in
                !ignored.contains { line.contains($0) }
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - CLIProcessRunner

/// Executes one streaming CLI subprocess with POSIX pipe readers and a 3-way EOF barrier.
///
/// Completion is delivered once, only after the child exits and both stdout/stderr readers
/// have drained all bytes, preventing exit races from dropping trailing deltas or usage events.
final class CLIProcessRunner: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    /// Runs `invocation`, streaming each complete stdout line on a serial queue until EOF or abort.
    func run(
        _ invocation: CLIInvocation,
        logger: CLIRunLogger? = nil,
        onStdoutLine: @escaping @Sendable (String) -> CLIStreamDirective
    ) async throws
        -> CLIProcessResult {
        if checkIsCancelled() {
            return .cancelled()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else {
                        continuation.resume(returning: .cancelled())
                        return
                    }
                    execute(
                        invocation,
                        logger: logger,
                        onStdoutLine: onStdoutLine,
                        continuation: continuation
                    )
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    /// Terminates the running subprocess (`SIGTERM`, escalating to `SIGKILL` after 2 seconds).
    func cancel() {
        let processToTerminate = stateLock.withLock { () -> Process? in
            isCancelled = true
            let current = process
            process = nil
            return current
        }
        Self.terminateProcess(processToTerminate)
    }

    // MARK: Private

    /// Mutable per-invocation state accessed exclusively on `ioQueue`.
    private final class OutputBuffers: @unchecked Sendable {
        var stdoutFinished = false
        var stderrFinished = false
        var exitCode: Int?
        var readError: Error?
        var abortError: Error?
        var didFinalize = false
        var lineBuffer = CLILineBuffer()
        var stderrData = Data()
    }

    /// Immutable per-invocation wiring shared with pipe readers and termination handler.
    private final class InvocationContext: @unchecked Sendable {
        // MARK: Lifecycle

        init(
            startTime: Date,
            maxStderrBytes: Int,
            logger: CLIRunLogger?,
            isCancelled: @escaping @Sendable () -> Bool,
            stopProcess: @escaping @Sendable () -> (),
            onStdoutLine: @escaping @Sendable (String) -> CLIStreamDirective,
            continuation: CheckedContinuation<CLIProcessResult, Error>
        ) {
            self.startTime = startTime
            self.maxStderrBytes = maxStderrBytes
            self.logger = logger
            self.isCancelled = isCancelled
            self.stopProcess = stopProcess
            self.onStdoutLine = onStdoutLine
            self.continuation = continuation
        }

        // MARK: Internal

        let startTime: Date
        let maxStderrBytes: Int
        let logger: CLIRunLogger?
        let isCancelled: @Sendable () -> Bool
        let stopProcess: @Sendable () -> ()
        let onStdoutLine: @Sendable (String) -> CLIStreamDirective
        let continuation: CheckedContinuation<CLIProcessResult, Error>
        let buffers = OutputBuffers()
        let ioQueue = DispatchQueue(label: "com.easydict.cli-process-runner-io", qos: .userInitiated)

        func shouldStopReading() -> Bool {
            readLock.withLock { stopReading }
        }

        func markStopReading() {
            readLock.withLock { stopReading = true }
        }

        // MARK: Private

        private let readLock = NSLock()
        private var stopReading = false
    }

    private let stateLock = NSLock()
    private var process: Process?
    private var isCancelled = false

    private static func terminateProcess(_ process: Process?) {
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    private static func writeStandardInput(_ data: Data, to pipe: Pipe) {
        DispatchQueue.global(qos: .userInitiated).async {
            let handle = pipe.fileHandleForWriting
            let fd = handle.fileDescriptor
            // Prevent SIGPIPE from terminating the host process if the child exits before reading stdin.
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            defer { try? handle.close() }

            data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let written = Darwin.write(
                        fd,
                        baseAddress.advanced(by: offset),
                        rawBuffer.count - offset
                    )
                    if written > 0 {
                        offset += written
                    } else if written < 0, errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    private static func startReader(
        _ handle: FileHandle,
        isStandardOutput: Bool,
        context: InvocationContext
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = handle.fileDescriptor
            do {
                var bytes = [UInt8](repeating: 0, count: 65_536)
                while !context.shouldStopReading() {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&descriptor, 1, 100)
                    if ready < 0 {
                        let pollErrno = errno
                        if pollErrno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(pollErrno))
                    }
                    if ready == 0 { continue }

                    let count = bytes.withUnsafeMutableBytes {
                        Darwin.read(fd, $0.baseAddress, $0.count)
                    }
                    if count < 0 {
                        let readErrno = errno
                        if readErrno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(readErrno))
                    }
                    guard count > 0 else { break }

                    let data = Data(bytes.prefix(count))
                    context.ioQueue.sync {
                        guard !context.buffers.didFinalize else { return }
                        if isStandardOutput {
                            let lines = context.buffers.lineBuffer.append(data)
                            if let logger = context.logger, !lines.isEmpty {
                                logger.appendStdout(lines.joined(separator: "\n") + "\n")
                            }
                            dispatchLines(lines, context: context)
                        } else {
                            appendCapped(data, to: &context.buffers.stderrData, maxBytes: context.maxStderrBytes)
                        }
                    }
                }
            } catch {
                context.ioQueue.async {
                    guard !context.buffers.didFinalize else { return }
                    if context.buffers.readError == nil {
                        context.buffers.readError = error
                    }
                    context.stopProcess()
                }
            }

            try? handle.close()
            context.ioQueue.async {
                if isStandardOutput {
                    context.buffers.stdoutFinished = true
                } else {
                    context.buffers.stderrFinished = true
                }
                finishIfReady(context)
            }
        }
    }

    private static func dispatchLines(_ lines: [String], context: InvocationContext) {
        guard context.buffers.abortError == nil else { return }
        for line in lines {
            if case let .abort(error) = context.onStdoutLine(line) {
                context.buffers.abortError = error
                context.stopProcess()
                return
            }
        }
    }

    private static func appendCapped(_ data: Data, to buffer: inout Data, maxBytes: Int) {
        guard maxBytes > 0 else { return }
        buffer.append(data)
        if buffer.count > maxBytes {
            var trimmed = buffer.suffix(maxBytes)
            // Advance past any UTF-8 continuation bytes so front truncation does not split a code point.
            while let first = trimmed.first, (first & 0xC0) == 0x80 {
                trimmed = trimmed.dropFirst()
            }
            buffer = Data(trimmed)
        }
    }

    private static func finishIfReady(_ context: InvocationContext) {
        let buffers = context.buffers
        guard let exitCode = buffers.exitCode,
              buffers.stdoutFinished, buffers.stderrFinished, !buffers.didFinalize
        else { return }
        buffers.didFinalize = true

        if let remainder = buffers.lineBuffer.flushRemainder() {
            context.logger?.appendStdout(remainder + "\n")
            if buffers.abortError == nil {
                dispatchLines([remainder], context: context)
            }
        }

        let stderrText = String(data: buffers.stderrData, encoding: .utf8) ?? ""
        let duration = Date().timeIntervalSince(context.startTime)
        context.logger?.finish(stderr: stderrText, exitCode: exitCode, duration: duration)

        context.continuation.resume(
            returning: CLIProcessResult(
                exitCode: exitCode,
                wasCancelled: context.isCancelled(),
                stderr: stderrText,
                duration: duration,
                readError: buffers.readError,
                abortError: buffers.abortError
            )
        )
    }

    private func execute(
        _ invocation: CLIInvocation,
        logger: CLIRunLogger?,
        onStdoutLine: @escaping @Sendable (String) -> CLIStreamDirective,
        continuation: CheckedContinuation<CLIProcessResult, Error>
    ) {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = invocation.stdinData != nil ? Pipe() : nil

        process.executableURL = invocation.executableURL
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.currentDirectoryURL = invocation.workingDirectoryURL
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        var launched = false
        defer {
            // Parent must close child-side pipe ends so readers observe EOF after exit.
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdinPipe?.fileHandleForReading.close()
            if !launched {
                process.terminationHandler = nil
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
                try? stdinPipe?.fileHandleForWriting.close()
            }
        }

        let context = InvocationContext(
            startTime: Date(),
            maxStderrBytes: invocation.maxStderrBytes,
            logger: logger,
            isCancelled: { [weak self] in self?.checkIsCancelled() ?? true },
            stopProcess: { [weak process] in Self.terminateProcess(process) },
            onStdoutLine: onStdoutLine,
            continuation: continuation
        )

        process.terminationHandler = { terminatedProcess in
            let exitCode = Int(terminatedProcess.terminationStatus)
            context.ioQueue.async {
                context.buffers.exitCode = exitCode
                Self.finishIfReady(context)
                // Bound the post-exit pipe wait so a grandchild holding stdout/stderr open
                // cannot stall cancellation or completion indefinitely.
                if !context.buffers.didFinalize {
                    context.ioQueue.asyncAfter(deadline: .now() + 2) {
                        guard !context.buffers.didFinalize else { return }
                        context.markStopReading()
                        context.buffers.stdoutFinished = true
                        context.buffers.stderrFinished = true
                        Self.finishIfReady(context)
                    }
                }
            }
        }

        guard setProcessIfNotCancelled(process) else {
            continuation.resume(returning: .cancelled())
            return
        }

        do {
            try process.run()
            launched = true
        } catch {
            clearProcess(process)
            continuation.resume(throwing: error)
            return
        }

        context.ioQueue.sync { context.logger?.start() }
        Self.startReader(stdoutPipe.fileHandleForReading, isStandardOutput: true, context: context)
        Self.startReader(stderrPipe.fileHandleForReading, isStandardOutput: false, context: context)

        if let stdinData = invocation.stdinData, let stdinPipe {
            Self.writeStandardInput(stdinData, to: stdinPipe)
        }

        if checkIsCancelled() {
            Self.terminateProcess(process)
        }
    }

    private func checkIsCancelled() -> Bool {
        stateLock.withLock { isCancelled }
    }

    private func setProcessIfNotCancelled(_ newProcess: Process) -> Bool {
        stateLock.withLock {
            guard !isCancelled else { return false }
            process = newProcess
            return true
        }
    }

    private func clearProcess(_ target: Process) {
        stateLock.withLock {
            if process === target {
                process = nil
            }
        }
    }
}
