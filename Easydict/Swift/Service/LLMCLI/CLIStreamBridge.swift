//
//  CLIStreamBridge.swift
//  Easydict
//

import Foundation

// MARK: - CLIStreamBridge

/// Bridges one-shot CLI runner execution into `AsyncThrowingStream<String, Error>`.
///
/// Tracks the latest active request ID and task so a superseded or cancelled request
/// stops pre-launch work immediately and cannot overwrite newer `tokenUsage` state.
final class CLIStreamBridge: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    /// Starts a new stream, cancelling any prior in-flight request tracked by this bridge.
    ///
    /// `prepareNewRequest` runs under `lock` atomically with switching `activeRequestID`
    /// (and should only reset lightweight state such as `tokenUsage = nil`, without acquiring
    /// external runner locks).
    func makeStream<Usage>(
        cancelPrevious: () -> (),
        prepareNewRequest: () -> () = {},
        run: @escaping @Sendable (_ yield: @escaping @Sendable (String) -> ()) async throws -> Usage?,
        onCancel: @escaping @Sendable () -> (),
        onUsage: @escaping @Sendable (Usage?) -> ()
    )
        -> AsyncThrowingStream<String, Error> {
        cancelPrevious()
        let requestID = UUID()
        lock.withLock {
            activeTask?.cancel()
            activeTask = nil
            activeRequestID = requestID
            prepareNewRequest()
        }

        return AsyncThrowingStream { [weak self] continuation in
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                defer {
                    self?.clearTaskIfCurrent(requestID)
                }
                do {
                    try Task.checkCancellation()
                    let usage = try await run { chunk in
                        continuation.yield(chunk)
                    }
                    self?.commitUsageIfCurrent(requestID) {
                        onUsage(usage)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    // Preserve LocalizedError.errorDescription for CLI error enums.
                    // QueryError.queryError(from:) uses String(describing:) as a fallback,
                    // which would expose raw enum text instead of a localized message.
                    let queryError = (error as? QueryError)
                        ?? QueryError(type: .api, message: error.localizedDescription)
                    continuation.finish(throwing: queryError)
                }
            }

            self?.storeTaskIfCurrent(task, for: requestID)

            continuation.onTermination = { _ in
                task.cancel()
                onCancel()
            }
        }
    }

    /// Invalidates the currently tracked request and cancels any pre-launch task.
    func invalidate() {
        let taskToCancel = lock.withLock { () -> Task<(), Never>? in
            activeRequestID = nil
            let current = activeTask
            activeTask = nil
            return current
        }
        taskToCancel?.cancel()
    }

    // MARK: Private

    private let lock = NSLock()
    private var activeRequestID: UUID?
    private var activeTask: Task<(), Never>?

    private func commitUsageIfCurrent(_ requestID: UUID, commit: () -> ()) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            commit()
        }
    }

    private func storeTaskIfCurrent(_ task: Task<(), Never>, for requestID: UUID) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard activeRequestID == requestID else { return true }
            activeTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func clearTaskIfCurrent(_ requestID: UUID) {
        lock.withLock {
            if activeRequestID == requestID {
                activeTask = nil
            }
        }
    }
}
