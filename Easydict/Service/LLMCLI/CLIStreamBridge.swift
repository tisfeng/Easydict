//
//  CLIStreamBridge.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CLIDebugFileLogger

#if AGENT_CLI_DEBUG
/// Lightweight file-only CLI request logger enabled in `AGENT_CLI_DEBUG` builds.
final class CLIDebugFileLogger: @unchecked Sendable {
    // MARK: Lifecycle

    init(logDirectory: @escaping @Sendable () -> URL, command: String, prompt: String) {
        self.logDirectory = logDirectory
        self.command = command
        self.prompt = prompt
    }

    // MARK: Internal

    func writeCompletion(
        stderr: String,
        exitCode: Int,
        duration: TimeInterval,
        usage: String = ""
    ) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let fileName = "\(timestamp.replacingOccurrences(of: ":", with: "-"))_\(UUID().uuidString.lowercased()).log"
        let usageLine = usage.isEmpty ? "" : "\n[USAGE] \(usage)"
        let body = """
        [REQUEST] \(timestamp)
        Command: \(command)
        Prompt: \(prompt)
        ---
        [STDERR] \(stderr.isEmpty ? "(none)" : stderr)\(usageLine)
        [EXIT] code=\(exitCode)  duration=\(String(format: "%.1f", duration))s

        """
        queue.async { [logDirectory] in
            let dir = logDirectory()
            try? AppPathManager.current.ensureDirectoryExists(at: dir)
            try? Data(body.utf8).write(to: dir.appendingPathComponent(fileName), options: .atomic)
        }
    }

    // MARK: Private

    private let logDirectory: @Sendable () -> URL
    private let command: String
    private let prompt: String
    private let queue = DispatchQueue(label: "com.easydict.cli-debug-logger", qos: .utility)
}
#endif

// MARK: - CLIStreamBridge

/// Bridges async CLI execution into `AsyncThrowingStream<String, Error>` with generation-safe cancellation.
final class CLIStreamBridge: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    func makeStream<Usage>(
        prepareNewRequest: () -> () = {},
        run: @escaping @Sendable (_ yield: @escaping @Sendable (String) -> ()) async throws -> Usage?,
        onCancel: @escaping @Sendable () -> (),
        onUsage: @escaping @Sendable (Usage?) -> ()
    )
        -> AsyncThrowingStream<String, Error> {
        let (requestID, previousCancel) = lock.withLock { () -> (UUID, (@Sendable () -> ())?) in
            let nextID = UUID()
            activeTask?.cancel()
            activeTask = nil
            let oldCancel = activeCancel
            activeCancel = onCancel
            activeRequestID = nextID
            prepareNewRequest()
            return (nextID, oldCancel)
        }
        previousCancel?()

        return AsyncThrowingStream { [weak self] continuation in
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                var completedNormally = false
                defer {
                    self?.clearIfCurrent(requestID, clearCancel: completedNormally)
                }
                do {
                    try Task.checkCancellation()
                    let usage = try await run { chunk in
                        continuation.yield(chunk)
                    }
                    try Task.checkCancellation()
                    completedNormally = true
                    self?.commitUsageIfCurrent(requestID) { onUsage(usage) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    let queryError = (error as? QueryError)
                        ?? QueryError(type: .api, message: error.localizedDescription)
                    continuation.finish(throwing: queryError)
                }
            }

            self?.storeTaskIfCurrent(task, for: requestID, fallbackCancel: onCancel)

            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.cancelIfCurrent(requestID, fallbackCancel: onCancel)
            }
        }
    }

    func invalidate() {
        let (taskToCancel, cancelHook) = lock.withLock { () -> (Task<(), Never>?, (@Sendable () -> ())?) in
            activeRequestID = nil
            let task = activeTask
            let hook = activeCancel
            activeTask = nil
            activeCancel = nil
            return (task, hook)
        }
        taskToCancel?.cancel()
        cancelHook?()
    }

    // MARK: Private

    private let lock = NSLock()
    private var activeRequestID: UUID?
    private var activeTask: Task<(), Never>?
    private var activeCancel: (@Sendable () -> ())?

    private func commitUsageIfCurrent(_ requestID: UUID, commit: () -> ()) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            commit()
        }
    }

    private func storeTaskIfCurrent(_ task: Task<(), Never>, for requestID: UUID, fallbackCancel: () -> ()) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard activeRequestID == requestID else { return true }
            activeTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
            fallbackCancel()
        }
    }

    private func cancelIfCurrent(_ requestID: UUID, fallbackCancel: () -> ()) {
        let hook = lock.withLock { () -> (@Sendable () -> ())? in
            guard activeRequestID == requestID else { return nil }
            let captured = activeCancel
            activeCancel = nil
            return captured
        }
        if let hook {
            hook()
        } else {
            fallbackCancel()
        }
    }

    private func clearIfCurrent(_ requestID: UUID, clearCancel: Bool) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            activeTask = nil
            if clearCancel { activeCancel = nil }
        }
    }
}

// MARK: - CLIStreamPrompt

/// Formats `ChatMessage` arrays into prompt strings expected by local LLM CLIs.
enum CLIStreamPrompt {
    static func splitSystemAndConversation(
        from messages: [ChatMessage]
    )
        -> (systemPrompt: String?, conversationPrompt: String) {
        let systemPrompt = messages
            .filter { $0.role == .system }
            .map(\.content)
            .joined(separator: "\n\n")
        let conversationPrompt = messages
            .filter { $0.role != .system }
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
        return (systemPrompt.isEmpty ? nil : systemPrompt, conversationPrompt)
    }

    static func combinedRolePrefixed(from messages: [ChatMessage]) -> String {
        messages
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
    }
}
