//
//  PluginRuntimeManager.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - PluginRuntimeManaging

/// Abstraction over the sandboxed plugin execution runtime for `PluginQueryService`.
protocol PluginRuntimeManaging: Sendable {
    func execute(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy, permissions: PluginPermissions
    ) async throws
        -> PluginTranslateResult

    func executeStream(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy, permissions: PluginPermissions,
        onChunk: @escaping @Sendable (PluginStreamChunk) -> ()
    ) async throws
        -> PluginTranslateResult

    func executeAction(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy, permissions: PluginPermissions
    ) async throws
        -> PluginActionExecutionResult

    func cancel(requestID: String)
}

extension PluginRuntimeManaging {
    func execute(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy
    ) async throws
        -> PluginTranslateResult {
        try await execute(request, networkPolicy: networkPolicy, permissions: PluginPermissions())
    }

    func executeStream(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions = PluginPermissions(),
        onChunk: @escaping @Sendable (PluginStreamChunk) -> ()
    ) async throws
        -> PluginTranslateResult {
        let result = try await execute(request, networkPolicy: networkPolicy, permissions: permissions)
        onChunk(PluginStreamChunk(text: result.text, detectedLanguage: result.detectedLanguage, isFinished: true))
        return result
    }

    func executeAction(
        _ request: PluginExecutionRequest, networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions = PluginPermissions()
    ) async throws
        -> PluginActionExecutionResult {
        let result = try await execute(request, networkPolicy: networkPolicy, permissions: permissions)
        return PluginActionExecutionResult(ok: true, message: result.text.isEmpty ? nil : result.text)
    }
}

// MARK: - PluginRuntimeManager

/// Manages the host <-> `PluginRunner.xpc` connection, host-proxied HTTP/crypto callbacks,
/// watchdog timeouts, and hard process termination + recovery on wedged JS execution.
final class PluginRuntimeManager: PluginRuntimeManaging, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        serviceName: String = PluginXPCConstants.serviceName,
        httpClient: PluginHTTPClient = PluginHTTPClient(),
        secretStore: PluginSecretStoring? = nil,
        storage: PluginStorage = PluginStorage(),
        hostCapabilities: PluginHostCapabilities = PluginHostCapabilities(),
        logHandler: (@Sendable (String, String, String) -> ())? = nil
    ) {
        self.serviceName = serviceName
        self.httpClient = httpClient
        self.secretStore = secretStore ?? httpClient.secretStore
        self.storage = storage
        self.hostCapabilities = hostCapabilities
        self.logHandler = logHandler
    }

    deinit {
        stateLock.withLock {
            connection?.invalidate()
            connection = nil
        }
    }

    // MARK: Internal

    static let shared = PluginRuntimeManager()

    let httpClient: PluginHTTPClient
    let storage: PluginStorage
    let hostCapabilities: PluginHostCapabilities

    /// Returns the live `PluginRunner` process ID (launching the XPC service if needed).
    func currentRunnerPID() async throws -> Int32 {
        let activeConnection = ensureConnection()
        return try await withCheckedThrowingContinuation { continuation in
            let resumeOnce = ResumeOnce<Int32>(continuation)
            let proxy = activeConnection.remoteObjectProxyWithErrorHandler { error in
                resumeOnce.resume(throwing: PluginError(nsError: error as NSError))
            } as? PluginRunnerXPCProtocol

            guard let proxy else {
                return resumeOnce.resume(
                    throwing: PluginError(code: .runnerCrashed, message: "PluginRunner XPC proxy unavailable.")
                )
            }

            proxy.ping { [weak self] pid in
                self?.stateLock.withLock {
                    if self?.connection === activeConnection { self?.cachedRunnerPID = pid }
                }
                resumeOnce.resume(returning: pid)
            }
        }
    }

    func execute(
        _ request: PluginExecutionRequest,
        networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions = PluginPermissions()
    ) async throws
        -> PluginTranslateResult {
        try await executeInternal(request, networkPolicy: networkPolicy, permissions: permissions, onStreamChunk: nil)
    }

    func executeStream(
        _ request: PluginExecutionRequest,
        networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions = PluginPermissions(),
        onChunk: @escaping @Sendable (PluginStreamChunk) -> ()
    ) async throws
        -> PluginTranslateResult {
        try await executeInternal(
            request,
            networkPolicy: networkPolicy,
            permissions: permissions,
            onStreamChunk: onChunk
        )
    }

    func executeAction(
        _ request: PluginExecutionRequest,
        networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions = PluginPermissions()
    ) async throws
        -> PluginActionExecutionResult {
        let result = try await executeInternal(
            request,
            networkPolicy: networkPolicy,
            permissions: permissions,
            onStreamChunk: nil
        )
        return PluginActionExecutionResult(ok: true, message: result.text.isEmpty ? nil : result.text)
    }

    func cancel(requestID: String) {
        let (entry, activeConnection) = stateLock.withLock { () -> (PendingRequest?, NSXPCConnection?) in
            let removed = pendingRequests.removeValue(forKey: requestID)
            if removed == nil, preparingRequestIDs.contains(requestID) {
                cancelledRequestIDs.insert(requestID)
            }
            let conn = removed?.targetConnection ?? connection
            if let removed, let conn {
                cancellingPluginIDs[requestID] = removed.pluginID
                // Keep a short grace-period watchdog until Runner acknowledges JS exit so
                // spinning synchronous JS cannot survive caller cancellation indefinitely.
                let graceNanos = UInt64(PluginXPCConstants.cancelGracePeriodSeconds * 1_000_000_000)
                let graceTask = Task.detached(priority: .high) { [weak self] in
                    guard (try? await Task.sleep(nanoseconds: graceNanos)) != nil else { return }
                    self?.handleCancelGraceTimeout(requestID: requestID, targetConnection: conn)
                }
                cancellingWatchdogs[requestID]?.cancel()
                cancellingWatchdogs[requestID] = graceTask
            }
            return (removed, conn)
        }

        entry?.watchdogTask?.cancel()
        if let activeConnection, entry != nil {
            let proxy = activeConnection.remoteObjectProxy as? PluginRunnerXPCProtocol
            proxy?.cancelRequest(requestID)
        }
        cancelHTTPRequests(forParentRequestID: requestID)
        hostCapabilities.clearInvocationState(requestID: requestID)
        entry?.resumeOnce.resume(throwing: CancellationError())
    }

    // MARK: Private

    private struct PendingRequest {
        let requestID: String
        let pluginID: String
        let networkPolicy: PluginNetworkPolicy
        let permissions: PluginPermissions
        let allowDirectSecretRead: Bool
        let allowedSigningAlgorithms: Set<String>
        let resumeOnce: ResumeOnce<PluginTranslateResult>
        let targetConnection: NSXPCConnection
        let idleTimeoutSeconds: TimeInterval
        let absoluteDeadline: Date
        var watchdogToken: UUID
        var watchdogTask: Task<(), Never>?
        var onStreamChunk: (@Sendable (PluginStreamChunk) -> ())?
    }

    private let serviceName: String
    private let secretStore: PluginSecretStoring?
    private let logHandler: (@Sendable (String, String, String) -> ())?

    private let stateLock = NSLock()
    private var connection: NSXPCConnection?
    private var cachedRunnerPID: Int32?
    private var pendingRequests: [String: PendingRequest] = [:]
    private var preparingRequestIDs: Set<String> = []
    private var cancelledRequestIDs: Set<String> = []
    private var cancellingPluginIDs: [String: String] = [:]
    private var cancellingWatchdogs: [String: Task<(), Never>] = [:]
    private var activeHTTPRequestIDsByParent: [String: Set<String>] = [:]
}

// MARK: - Host XPC Callbacks

extension PluginRuntimeManager {
    private func authoritativeRequest(for requestID: String) -> PendingRequest? {
        stateLock.withLock { pendingRequests[requestID] }
    }

    private func unauthorizedRequestError(requestID: String) -> NSError {
        PluginError(
            code: .unauthorized,
            message: "Unknown or inactive plugin request '\(requestID)'."
        ).asNSError
    }

    private func replyError(_ error: Error, fallbackCode: PluginErrorCode, reply: (Data?, NSError?) -> ()) {
        let pluginError = (error as? PluginError)
            ?? PluginError(code: fallbackCode, message: error.localizedDescription)
        reply(nil, pluginError.asNSError)
    }

    private func runnerProxy() -> PluginRunnerXPCProtocol? {
        stateLock.withLock { connection }?.remoteObjectProxy as? PluginRunnerXPCProtocol
    }

    private func makeScopedHTTPRequest(
        requestID: String, entry: PendingRequest, payload: Data
    ) throws
        -> PluginHTTPRequest {
        let decoded = try JSONDecoder().decode(PluginHTTPRequest.self, from: payload)
        let scopedID = decoded.requestID.hasPrefix("\(requestID)::")
            ? decoded.requestID : "\(requestID)::\(decoded.requestID)"
        return PluginHTTPRequest(
            requestID: scopedID, pluginID: entry.pluginID, url: decoded.url, method: decoded.method,
            headers: decoded.headers, bodyBase64: decoded.bodyBase64, timeoutSeconds: decoded.timeoutSeconds,
            credentialID: decoded.credentialID, auth: decoded.auth
        )
    }

    fileprivate func handleHostStartHTTPStream(
        requestID: String, payload requestData: Data, reply: @escaping (Data?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        let httpRequest: PluginHTTPRequest
        do {
            httpRequest = try makeScopedHTTPRequest(requestID: requestID, entry: entry, payload: requestData)
        } catch {
            return reply(
                nil,
                PluginError(code: .invalidRequest, message: "Invalid HTTP stream request: \(error)").asNSError
            )
        }

        let streamID = httpRequest.requestID
        stateLock.withLock { _ = activeHTTPRequestIDsByParent[requestID, default: []].insert(streamID) }
        let replyLock = NSLock()
        let repliedFlag = LockedFlag()
        let replyOnce: @Sendable (Data?, NSError?) -> () = { data, error in
            let shouldReply = replyLock.withLock {
                guard !repliedFlag.value else { return false }
                repliedFlag.value = true
                return true
            }
            if shouldReply { reply(data, error) }
        }

        Task { [weak self] in
            guard let self else { return }
            defer { stateLock.withLock { _ = self.activeHTTPRequestIDsByParent[requestID]?.remove(streamID) } }
            do {
                let metadata = try await httpClient.performStream(
                    httpRequest,
                    policy: entry.networkPolicy,
                    onHeaders: { if let encoded = try? JSONEncoder().encode($0) { replyOnce(encoded, nil) } },
                    onChunk: { [weak self] chunkData in
                        guard let self else { return }
                        bumpStreamingWatchdog(for: requestID)
                        runnerProxy()?.deliverHTTPStreamChunk(streamID, chunkBase64: chunkData.base64EncodedString())
                    }
                )
                if let encoded = try? JSONEncoder().encode(metadata) { replyOnce(encoded, nil) }
                runnerProxy()?.finishHTTPStream(streamID, error: nil)
            } catch {
                let err = (error as? PluginError) ?? PluginError(code: .httpFailed, message: error.localizedDescription)
                if !replyLock.withLock({ repliedFlag.value }) {
                    replyOnce(nil, err.asNSError)
                } else {
                    runnerProxy()?.finishHTTPStream(streamID, error: err.asNSError)
                }
            }
        }
    }

    fileprivate func handleHostTranslateStreamChunk(requestID: String, chunkData: Data) {
        guard let chunk = try? JSONDecoder().decode(PluginStreamChunk.self, from: chunkData) else { return }
        bumpStreamingWatchdog(for: requestID)
        stateLock.withLock { pendingRequests[requestID]?.onStreamChunk }?(chunk)
    }

    fileprivate func handleHostStorageRequest(
        requestID: String, payload requestData: Data, reply: @escaping (Data?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        guard entry.permissions.allowsStorage else {
            return reply(nil, PluginError(
                code: .unauthorized, message: "Plugin '\(entry.pluginID)' does not have 'permissions.storage: true'."
            ).asNSError)
        }
        do {
            let decoded = try JSONDecoder().decode(PluginStorageRequest.self, from: requestData)
            let sanitized = PluginStorageRequest(
                pluginID: entry.pluginID, operation: decoded.operation, key: decoded.key, jsonValue: decoded.jsonValue
            )
            reply(try JSONEncoder().encode(try storage.handle(sanitized)), nil)
        } catch {
            replyError(error, fallbackCode: .scriptError, reply: reply)
        }
    }

    fileprivate func handleHostCapability(
        requestID: String, payload requestData: Data, reply: @escaping (Data?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        guard let decoded = try? JSONDecoder().decode(PluginCapabilityRequest.self, from: requestData) else {
            return reply(nil, PluginError(code: .invalidRequest, message: "Invalid capability request.").asNSError)
        }
        let sanitized = PluginCapabilityRequest(
            requestID: requestID, pluginID: entry.pluginID, kind: decoded.kind, payloadJSON: decoded.payloadJSON
        )
        Task { [weak self] in
            guard let self else { return }
            do {
                reply(
                    try JSONEncoder().encode(try await hostCapabilities.handle(
                        sanitized,
                        permissions: entry.permissions
                    )),
                    nil
                )
            } catch {
                replyError(error, fallbackCode: .scriptError, reply: reply)
            }
        }
    }

    fileprivate func handleHostHTTPRequest(
        requestID: String, payload requestData: Data, reply: @escaping (Data?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        let httpRequest: PluginHTTPRequest
        do {
            httpRequest = try makeScopedHTTPRequest(requestID: requestID, entry: entry, payload: requestData)
        } catch {
            return reply(
                nil,
                PluginError(code: .invalidRequest, message: "Invalid HTTP request payload: \(error)").asNSError
            )
        }
        let scopedHTTPID = httpRequest.requestID
        stateLock.withLock { _ = activeHTTPRequestIDsByParent[requestID, default: []].insert(scopedHTTPID) }
        Task { [weak self] in
            guard let self else { return }
            defer { stateLock.withLock { _ = self.activeHTTPRequestIDsByParent[requestID]?.remove(scopedHTTPID) } }
            do {
                reply(
                    try JSONEncoder().encode(try await httpClient.perform(httpRequest, policy: entry.networkPolicy)),
                    nil
                )
            } catch {
                replyError(error, fallbackCode: .httpFailed, reply: reply)
            }
        }
    }

    fileprivate func handleHostCancelHTTPRequest(_ requestID: String) { httpClient.cancel(requestID: requestID) }

    fileprivate func handleHostComputeCrypto(
        requestID: String, payload requestData: Data, reply: @escaping (Data?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        do {
            let decoded = try JSONDecoder().decode(PluginCryptoRequest.self, from: requestData)
            let sanitized = PluginCryptoRequest(
                pluginID: entry.pluginID, algorithm: decoded.algorithm, dataBase64: decoded.dataBase64,
                inputParts: decoded.inputParts, keyCredentialID: decoded.keyCredentialID,
                keyUTF8: decoded.keyUTF8, outputEncoding: decoded.outputEncoding
            )
            // Fail closed whenever any Keychain/credential secret is referenced by the crypto call.
            if sanitized.usesSecret, !entry.allowedSigningAlgorithms.contains(sanitized.algorithm.lowercased()) {
                throw PluginError(
                    code: .unauthorized,
                    message: "Signing algorithm '\(sanitized.algorithm)' is not permitted by manifest."
                )
            }
            let response = try PluginCryptoHelper.compute(
                sanitized, credentialStore: httpClient.credentialStore, secretStore: secretStore
            )
            reply(try JSONEncoder().encode(response), nil)
        } catch {
            replyError(error, fallbackCode: .cryptoError, reply: reply)
        }
    }

    fileprivate func handleHostLog(requestID: String, level: String, message: String) {
        let pluginID = stateLock.withLock {
            pendingRequests[requestID]?.pluginID ?? cancellingPluginIDs[requestID]
        }
        guard let pluginID else { return }
        logHandler?(level, pluginID, message)
    }

    fileprivate func handleHostReadSecret(
        requestID: String, key: String, reply: @escaping (String?, NSError?) -> ()
    ) {
        guard let entry = authoritativeRequest(for: requestID) else {
            return reply(nil, unauthorizedRequestError(requestID: requestID))
        }
        guard entry.allowDirectSecretRead else {
            let err = PluginError(
                code: .unauthorized, message: "Plugin '\(entry.pluginID)' is not authorized for direct secret reading."
            )
            return reply(nil, err.asNSError)
        }
        guard let secretStore else { return reply(nil, nil) }
        do {
            reply(try secretStore.secret(pluginID: entry.pluginID, key: key), nil)
        } catch {
            reply(nil, PluginError(code: .unauthorized, message: error.localizedDescription).asNSError)
        }
    }

    fileprivate func handleHostAcknowledgeRequestFinished(requestID: String) {
        let graceTask = stateLock.withLock { () -> Task<(), Never>? in
            cancelledRequestIDs.remove(requestID)
            cancellingPluginIDs.removeValue(forKey: requestID)
            return cancellingWatchdogs.removeValue(forKey: requestID)
        }
        graceTask?.cancel()
    }
}

// MARK: - Connection & Watchdog Lifecycle

extension PluginRuntimeManager {
    private func executeInternal(
        _ request: PluginExecutionRequest,
        networkPolicy: PluginNetworkPolicy,
        permissions: PluginPermissions,
        onStreamChunk: (@Sendable (PluginStreamChunk) -> ())?
    ) async throws
        -> PluginTranslateResult {
        stateLock.withLock {
            _ = preparingRequestIDs.insert(request.requestID)
        }
        defer {
            stateLock.withLock {
                preparingRequestIDs.remove(request.requestID)
                cancelledRequestIDs.remove(request.requestID)
            }
        }

        try Task.checkCancellation()

        // Ensure we have a live connection and know the runner PID before running untrusted JS
        // so the watchdog can reliably SIGKILL the process if JS enters an infinite loop.
        let activeConnection = ensureConnection()
        if cachedPID(for: activeConnection) == nil {
            _ = try await currentRunnerPID()
        }

        try Task.checkCancellation()

        let payloadData: Data
        do {
            payloadData = try JSONEncoder().encode(request)
        } catch {
            throw PluginError(code: .invalidRequest, message: "Failed to encode plugin request: \(error)")
        }

        let context = ExecutionSubmission(
            request: request,
            payloadData: payloadData,
            networkPolicy: networkPolicy,
            permissions: permissions,
            onStreamChunk: onStreamChunk
        )
        return try await withTaskCancellationHandler {
            try await executeOnConnection(activeConnection, submission: context)
        } onCancel: { [weak self] in
            self?.cancel(requestID: request.requestID)
        }
    }

    private func ensureConnection() -> NSXPCConnection {
        stateLock.withLock {
            if let existing = connection { return existing }
            let newConnection = NSXPCConnection(serviceName: serviceName)
            newConnection.remoteObjectInterface = NSXPCInterface(with: PluginRunnerXPCProtocol.self)
            newConnection.exportedInterface = NSXPCInterface(with: PluginHostXPCProtocol.self)
            newConnection.exportedObject = PluginHostXPCEndpoint(manager: self)
            newConnection.interruptionHandler = { [weak self, weak newConnection] in
                guard let self, let newConnection else { return }
                let err = PluginError(code: .runnerCrashed, message: "PluginRunner process was interrupted.")
                handleConnectionFailure(for: newConnection, error: err)
            }
            newConnection.invalidationHandler = { [weak self, weak newConnection] in
                guard let self, let newConnection else { return }
                let err = PluginError(code: .runnerCrashed, message: "PluginRunner connection was invalidated.")
                handleConnectionFailure(for: newConnection, error: err)
            }
            newConnection.resume()
            connection = newConnection
            cachedRunnerPID = nil
            return newConnection
        }
    }

    private func cachedPID(for targetConnection: NSXPCConnection) -> Int32? {
        stateLock.withLock {
            guard connection === targetConnection else { return nil }
            if let cachedRunnerPID, cachedRunnerPID > 0 { return cachedRunnerPID }
            let pid = targetConnection.processIdentifier
            return pid > 0 ? pid : nil
        }
    }

    private struct ExecutionSubmission: Sendable {
        let request: PluginExecutionRequest
        let payloadData: Data
        let networkPolicy: PluginNetworkPolicy
        let permissions: PluginPermissions
        let onStreamChunk: (@Sendable (PluginStreamChunk) -> ())?
    }

    private func executeOnConnection(
        _ activeConnection: NSXPCConnection,
        submission: ExecutionSubmission
    ) async throws
        -> PluginTranslateResult {
        let request = submission.request
        return try await withCheckedThrowingContinuation { continuation in
            let resumeOnce = ResumeOnce<PluginTranslateResult>(continuation)
            let clampedTimeout = min(max(request.timeoutSeconds, 0.05), PluginXPCConstants.maxTimeoutSeconds)
            let isStreaming = submission.onStreamChunk != nil
            let ceilingSeconds = isStreaming
                ? max(clampedTimeout, PluginXPCConstants.maxTimeoutSeconds)
                : clampedTimeout
            let absoluteDeadline = Date().addingTimeInterval(ceilingSeconds)
            let signingAlgorithms = Set((request.allowedSigningAlgorithms ?? []).map { $0.lowercased() })

            let shouldProceed = stateLock.withLock { () -> Bool in
                preparingRequestIDs.remove(request.requestID)
                if Task.isCancelled || cancelledRequestIDs.remove(request.requestID) != nil {
                    return false
                }
                let watchdogToken = UUID()
                let watchdogTask = makeWatchdogTask(
                    requestID: request.requestID,
                    watchdogToken: watchdogToken,
                    targetConnection: activeConnection,
                    delaySeconds: clampedTimeout,
                    reportedTimeoutSeconds: clampedTimeout
                )
                pendingRequests[request.requestID] = PendingRequest(
                    requestID: request.requestID,
                    pluginID: request.pluginID,
                    networkPolicy: submission.networkPolicy,
                    permissions: submission.permissions,
                    allowDirectSecretRead: request.allowDirectSecretRead,
                    allowedSigningAlgorithms: signingAlgorithms,
                    resumeOnce: resumeOnce,
                    targetConnection: activeConnection,
                    idleTimeoutSeconds: clampedTimeout,
                    absoluteDeadline: absoluteDeadline,
                    watchdogToken: watchdogToken,
                    watchdogTask: watchdogTask,
                    onStreamChunk: submission.onStreamChunk
                )
                return true
            }

            guard shouldProceed else {
                resumeOnce.resume(throwing: CancellationError())
                return
            }

            let proxy = activeConnection.remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.completePendingRequest(
                    requestID: request.requestID,
                    result: .failure(PluginError(nsError: error as NSError))
                )
            } as? PluginRunnerXPCProtocol

            guard let proxy else {
                completePendingRequest(
                    requestID: request.requestID,
                    result: .failure(PluginError(code: .runnerCrashed, message: "PluginRunner XPC proxy unavailable."))
                )
                return
            }

            proxy.execute(submission.payloadData) { [weak self] replyData, replyError in
                self?.handleExecuteReply(requestID: request.requestID, replyData: replyData, replyError: replyError)
            }
        }
    }

    private func handleExecuteReply(requestID: String, replyData: Data?, replyError: NSError?) {
        if let replyError {
            let pluginError = PluginError(nsError: replyError)
            let err: Error = pluginError.code == .cancelled ? CancellationError() : pluginError
            completePendingRequest(requestID: requestID, result: .failure(err))
            return
        }
        guard let replyData else {
            let err = PluginError(code: .invalidResult, message: "Empty response from PluginRunner.")
            completePendingRequest(requestID: requestID, result: .failure(err))
            return
        }
        do {
            let decoded = try JSONDecoder().decode(PluginTranslateResult.self, from: replyData)
            completePendingRequest(requestID: requestID, result: .success(decoded))
        } catch {
            let err = PluginError(code: .invalidResult, message: "Failed to decode plugin result: \(error)")
            completePendingRequest(requestID: requestID, result: .failure(err))
        }
    }

    private func makeWatchdogTask(
        requestID: String,
        watchdogToken: UUID,
        targetConnection: NSXPCConnection,
        delaySeconds: TimeInterval,
        reportedTimeoutSeconds: TimeInterval
    )
        -> Task<(), Never> {
        let timeoutNanoseconds = UInt64(max(delaySeconds, 0.05) * 1_000_000_000)
        return Task.detached(priority: .high) { [weak self] in
            guard (try? await Task.sleep(nanoseconds: timeoutNanoseconds)) != nil else { return }
            self?.handleWatchdogTimeout(
                requestID: requestID,
                expectedToken: watchdogToken,
                targetConnection: targetConnection,
                timeoutSeconds: reportedTimeoutSeconds
            )
        }
    }

    private func bumpStreamingWatchdog(for requestID: String) {
        stateLock.withLock {
            guard var entry = pendingRequests[requestID], entry.onStreamChunk != nil else { return }
            let remainingCeiling = entry.absoluteDeadline.timeIntervalSinceNow
            guard remainingCeiling > 0.05 else { return }
            let nextDelay = min(entry.idleTimeoutSeconds, remainingCeiling)
            let nextToken = UUID()
            entry.watchdogTask?.cancel()
            entry.watchdogToken = nextToken
            entry.watchdogTask = makeWatchdogTask(
                requestID: requestID,
                watchdogToken: nextToken,
                targetConnection: entry.targetConnection,
                delaySeconds: nextDelay,
                reportedTimeoutSeconds: entry.idleTimeoutSeconds
            )
            pendingRequests[requestID] = entry
        }
    }

    private func completePendingRequest(requestID: String, result: Result<PluginTranslateResult, Error>) {
        let entry = stateLock.withLock { () -> PendingRequest? in
            preparingRequestIDs.remove(requestID)
            cancelledRequestIDs.remove(requestID)
            guard let removed = pendingRequests.removeValue(forKey: requestID) else { return nil }
            cancellingPluginIDs.removeValue(forKey: requestID)
            return removed
        }
        guard let entry else { return }
        entry.watchdogTask?.cancel()
        cancelHTTPRequests(forParentRequestID: requestID)
        hostCapabilities.clearInvocationState(requestID: requestID)
        switch result {
        case let .success(value): entry.resumeOnce.resume(returning: value)
        case let .failure(error): entry.resumeOnce.resume(throwing: error)
        }
    }

    /// Hard-terminates the wedged `PluginRunner` process on watchdog expiration so infinite loops
    /// in JavaScriptCore cannot wedge the runner, then clears the connection so the next query
    /// spawns a clean runner process.
    private func handleWatchdogTimeout(
        requestID: String,
        expectedToken: UUID,
        targetConnection: NSXPCConnection,
        timeoutSeconds: TimeInterval
    ) {
        let (timedOutEntry, otherEntries, pidToKill) = stateLock.withLock {
            () -> (PendingRequest?, [PendingRequest], Int32?) in
            guard pendingRequests[requestID]?.watchdogToken == expectedToken,
                  let entry = pendingRequests.removeValue(forKey: requestID)
            else {
                return (nil, [], nil)
            }
            let (others, pid) = drainConnectionLocked(targetConnection)
            return (entry, others, pid)
        }
        guard let timedOutEntry else { return }

        cancelHTTPRequests(forParentRequestID: requestID)
        hostCapabilities.clearInvocationState(requestID: requestID)
        targetConnection.invalidate()
        if let pidToKill, pidToKill > 0, pidToKill != getpid() { terminateRunnerProcess(pid: pidToKill) }

        timedOutEntry.resumeOnce.resume(throwing: PluginError(
            code: .timeout,
            message: String(format: "Plugin execution timed out after %.2fs.", timeoutSeconds)
        ))
        failEntries(otherEntries, error: PluginError(
            code: .collateralRunnerRestart,
            message: "PluginRunner was restarted after another request timed out."
        ))
    }

    private func handleCancelGraceTimeout(requestID: String, targetConnection: NSXPCConnection) {
        let (otherEntries, pidToKill, shouldTerminate) = stateLock.withLock {
            () -> ([PendingRequest], Int32?, Bool) in
            guard cancellingWatchdogs.removeValue(forKey: requestID) != nil else { return ([], nil, false) }
            cancelledRequestIDs.remove(requestID)
            cancellingPluginIDs.removeValue(forKey: requestID)
            guard connection === targetConnection else { return ([], nil, false) }
            let (others, pid) = drainConnectionLocked(targetConnection)
            return (others, pid, true)
        }
        guard shouldTerminate else { return }

        targetConnection.invalidate()
        if let pidToKill, pidToKill > 0, pidToKill != getpid() { terminateRunnerProcess(pid: pidToKill) }
        failEntries(otherEntries, error: PluginError(
            code: .collateralRunnerRestart,
            message: "PluginRunner was restarted after a cancelled request failed to exit."
        ))
    }

    private func drainConnectionLocked(_ targetConnection: NSXPCConnection) -> ([PendingRequest], Int32?) {
        guard connection === targetConnection else { return ([], nil) }
        let pid = cachedRunnerPID ??
            (targetConnection.processIdentifier > 0 ? targetConnection.processIdentifier : nil)
        connection = nil
        cachedRunnerPID = nil
        let all = Array(pendingRequests.values)
        pendingRequests.removeAll()
        cancelledRequestIDs.formIntersection(preparingRequestIDs)
        cancellingPluginIDs.removeAll()
        for task in cancellingWatchdogs.values { task.cancel() }
        cancellingWatchdogs.removeAll()
        return (all, pid)
    }

    private func failEntries(_ entries: [PendingRequest], error: PluginError) {
        for entry in entries {
            entry.watchdogTask?.cancel()
            cancelHTTPRequests(forParentRequestID: entry.requestID)
            hostCapabilities.clearInvocationState(requestID: entry.requestID)
            entry.resumeOnce.resume(throwing: error)
        }
    }

    private func terminateRunnerProcess(pid: Int32) {
        _ = Darwin.kill(pid, SIGKILL)
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            if Darwin.kill(pid, 0) == -1, errno == ESRCH { break }
            usleep(10_000)
        }
    }

    private func handleConnectionFailure(for failedConnection: NSXPCConnection, error: PluginError) {
        failEntries(stateLock.withLock { drainConnectionLocked(failedConnection).0 }, error: error)
    }

    private func cancelHTTPRequests(forParentRequestID parentRequestID: String) {
        for id in stateLock.withLock({ activeHTTPRequestIDsByParent.removeValue(forKey: parentRequestID) ?? [] }) {
            httpClient.cancel(requestID: id)
        }
    }
}

// MARK: - PluginHostXPCEndpoint

private final class PluginHostXPCEndpoint: NSObject, PluginHostXPCProtocol {
    // MARK: Lifecycle

    init(manager: PluginRuntimeManager) { self.manager = manager }

    // MARK: Internal

    func performHTTPRequest(
        _ requestID: String,
        payload data: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    ) {
        forward(reply) { $0.handleHostHTTPRequest(requestID: requestID, payload: data, reply: reply) }
    }

    func startHTTPStream(_ requestID: String, payload data: Data, withReply reply: @escaping (Data?, NSError?) -> ()) {
        forward(reply) { $0.handleHostStartHTTPStream(requestID: requestID, payload: data, reply: reply) }
    }

    func cancelHTTPRequest(_ requestID: String) { manager?.handleHostCancelHTTPRequest(requestID) }

    func deliverTranslateStreamChunk(_ requestID: String, chunkData: Data) {
        manager?.handleHostTranslateStreamChunk(requestID: requestID, chunkData: chunkData)
    }

    func computeCrypto(_ requestID: String, payload data: Data, withReply reply: @escaping (Data?, NSError?) -> ()) {
        forward(reply) { $0.handleHostComputeCrypto(requestID: requestID, payload: data, reply: reply) }
    }

    func logMessage(_ requestID: String, level: String, message: String) {
        manager?.handleHostLog(requestID: requestID, level: level, message: message)
    }

    func readSecret(_ requestID: String, key: String, withReply reply: @escaping (String?, NSError?) -> ()) {
        guard let manager else { return reply(nil, Self.unavailableError) }
        manager.handleHostReadSecret(requestID: requestID, key: key, reply: reply)
    }

    func performStorageRequest(
        _ requestID: String,
        payload data: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    ) {
        forward(reply) { $0.handleHostStorageRequest(requestID: requestID, payload: data, reply: reply) }
    }

    func performHostCapability(
        _ requestID: String,
        payload data: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    ) {
        forward(reply) { $0.handleHostCapability(requestID: requestID, payload: data, reply: reply) }
    }

    func acknowledgeRequestFinished(_ requestID: String) {
        manager?.handleHostAcknowledgeRequestFinished(requestID: requestID)
    }

    // MARK: Private

    private static var unavailableError: NSError {
        PluginError(code: .runnerCrashed, message: "Plugin host unavailable.").asNSError
    }

    private weak var manager: PluginRuntimeManager?

    private func forward(_ reply: @escaping (Data?, NSError?) -> (), _ body: (PluginRuntimeManager) -> ()) {
        guard let manager else { return reply(nil, Self.unavailableError) }
        body(manager)
    }
}
