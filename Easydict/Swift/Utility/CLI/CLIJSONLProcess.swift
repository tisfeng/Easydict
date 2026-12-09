//
//  CLIJSONLProcess.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/09.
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

    init(
        maximumLineSize: Int = 20 * 1024 * 1024,
        maximumStderrSize: Int = 1024 * 1024,
        queueLabel: String = "com.easydict.cli-jsonl-io"
    ) {
        self.maximumLineSize = maximumLineSize
        self.maximumStderrSize = maximumStderrSize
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
            guard self.process == nil else { throw CLIJSONLProcessError.notRunning }
            self.process = process
        }
        do {
            try process.run()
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

    private let maximumLineSize: Int
    private let maximumStderrSize: Int
    private let stateLock = NSLock()
    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private var process: Process?
    private var context: Context?
    private var messageReceived: (@Sendable (Data) -> ())?
    private var terminationReceived: (@Sendable (Data) -> ())?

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
        let remainingStdout = context.stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let remainingStderr = context.stderrPipe.fileHandleForReading.readDataToEndOfFile()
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
