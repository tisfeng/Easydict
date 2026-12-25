//
//  CLIJSONLProcess.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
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

    var isRunning: Bool {
        stateLock.withLock { process?.isRunning == true }
    }

    var isTerminatedState: Bool {
        stateLock.withLock { isTerminated }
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

    /// Share one grace period across all children so shutdown time does not scale with request count.
    static func terminateAndWait(_ processes: [Process], timeout: TimeInterval = 2) {
        let running = processes.filter(\.isRunning)

        func waitForExit(timeout: TimeInterval) {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while running.contains(where: \.isRunning),
                  ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.02) }
        }

        for child in running { child.terminate() }
        waitForExit(timeout: timeout)
        for child in running where child.isRunning {
            kill(child.processIdentifier, SIGKILL)
        }
        waitForExit(timeout: 0.5)
    }

    /// Finish a one-shot stream only after all queued input has been written.
    func finishInput() {
        closeStdin(stateLock.withLock { context })
    }

    /// Starts the subprocess after letting `configure` set its executable, arguments, and environment.
    func start(
        preventSuddenTermination: Bool = false,
        configure: (Process) throws -> (),
        messageReceived: @escaping @Sendable (Data) -> (),
        terminated: @escaping @Sendable (Data, Int) -> ()
    ) throws {
        let context = Context()
        let process = Process()
        do {
            try configure(process)
            process.standardInput = context.stdinPipe
            _ = fcntl(context.stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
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
            // Keep the guard alive through asynchronous cancellation, even if the transport is released.
            let guardToken = preventSuddenTermination ? SuddenTerminationGuard() : nil
            process.terminationHandler = { [weak self, guardToken] terminatedProcess in
                withExtendedLifetime(guardToken) { self?.finish(terminatedProcess) }
            }

            try process.run()
            if stateLock.withLock({ isTerminated }) {
                // Cancellation may have arrived before run(), when there was no PID to signal.
                if preventSuddenTermination {
                    process.terminationHandler = nil
                    withExtendedLifetime(guardToken) { Self.terminateAndWait([process]) }
                } else {
                    process.terminate()
                }
                throw CLIJSONLProcessError.notRunning
            }
            try? context.stdinPipe.fileHandleForReading.close()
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
        guard let currentProcess else { return }
        Self.terminateAndWait([currentProcess], timeout: timeout)
    }

    // MARK: Private

    private final class SuddenTerminationGuard: Sendable {
        init() {
            ProcessInfo.processInfo.disableSuddenTermination()
        }

        deinit {
            ProcessInfo.processInfo.enableSuddenTermination()
        }
    }

    private final class Context: @unchecked Sendable {
        let stdinPipe = Pipe()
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
        closeStdin(context)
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
