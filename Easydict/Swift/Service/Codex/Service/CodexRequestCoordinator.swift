//
//  CodexRequestCoordinator.swift
//  Easydict
//
//  Created by Alfred on 2026/09/07.
//

import Combine
import Defaults
import Foundation

// MARK: - CodexRequestCoordinator

/// Coordinates Codex requests across factory-created service instances.
/// Registrations outlive process exit until the owning stream releases them, so
/// configuration changes also invalidate queued text and usage from finished work.
final class CodexRequestCoordinator: @unchecked Sendable {
    // MARK: Internal

    static let shared = CodexRequestCoordinator()

    func observe(uuid: String) {
        lock.lock()
        guard observers[uuid] == nil else { lock.unlock(); return }
        observers[uuid] = []
        lock.unlock()
        var subscriptions = Set<AnyCancellable>()
        Defaults.publisher(CodexServiceConfig.modelKey(uuid: uuid), options: [])
            .sink { [weak self] _ in
                self?.invalidate(uuid: uuid)
            }
            .store(in: &subscriptions)
        Defaults.publisher(CodexServiceConfig.effortKey(uuid: uuid), options: [])
            .sink { [weak self] _ in
                self?.invalidate(uuid: uuid)
            }
            .store(in: &subscriptions)
        lock.withLock { observers[uuid] = subscriptions }
    }

    func register(
        token: UUID,
        configuration: CodexServiceConfig,
        cancel: @escaping () -> ()
    ) throws {
        try lock.withLock {
            guard configuration == CodexServiceConfig(uuid: configuration.uuid) else {
                throw CancellationError()
            }
            requests[token] = Registration(configuration: configuration, cancel: cancel)
        }
    }

    func isCurrent(_ token: UUID) -> Bool {
        lock.withLock {
            guard let request = requests[token] else { return false }
            return request.configuration == CodexServiceConfig(uuid: request.configuration.uuid)
        }
    }

    func remove(_ token: UUID) {
        _ = lock.withLock { requests.removeValue(forKey: token) }
    }

    func invalidate(uuid: String? = nil) {
        let callbacks = lock.withLock { removeRequests(uuid: uuid) }
        for callback in callbacks { callback() }
    }

    @MainActor
    func reset() {
        invalidate()
        Task { await CodexAppServer.shared.invalidate() }
    }

    // MARK: Private

    private struct Registration {
        let configuration: CodexServiceConfig
        let cancel: () -> ()
    }

    private let lock = NSLock()
    private var requests: [UUID: Registration] = [:]
    private var observers: [String: Set<AnyCancellable>] = [:]

    /// Called only under lock; executing callbacks here would reverse the service lock order.
    private func removeRequests(uuid: String? = nil) -> [() -> ()] {
        let matches = requests.filter { uuid == nil || $0.value.configuration.uuid == uuid }
        for token in matches.keys { requests.removeValue(forKey: token) }
        return matches.values.map(\.cancel)
    }
}
