//
//  PluginXPCProtocol.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginXPCConstants

/// Shared constants for host <-> PluginRunner XPC communication.
enum PluginXPCConstants {
    static let serviceName = "com.izual.Easydict.PluginRunner"
    static let errorDomain = "com.izual.Easydict.PluginError"
    static let defaultTimeoutSeconds: TimeInterval = 15
    static let maxTimeoutSeconds: TimeInterval = 60
    static let cancelGracePeriodSeconds: TimeInterval = 1.5
    static let maxHTTPResponseBytes = 5 * 1024 * 1024
}

// MARK: - PluginRunnerXPCProtocol

/// Interface exported by the sandboxed `PluginRunner.xpc` service.
@objc(PluginRunnerXPCProtocol)
protocol PluginRunnerXPCProtocol {
    /// Executes a JavaScript plugin request encoded as JSON `PluginExecutionRequest`.
    /// Replies with JSON-encoded `PluginTranslateResult` or an `NSError` in `PluginXPCConstants.errorDomain`.
    func execute(_ requestData: Data, withReply reply: @escaping (Data?, NSError?) -> ())

    /// Best-effort cancellation of an in-flight request (aborts pending timers / fetch calls).
    func cancelRequest(_ requestID: String)

    /// Returns the current `PluginRunner` process ID for liveness and watchdog recovery verification.
    func ping(withReply reply: @escaping (Int32) -> ())

    /// Delivers a base64-encoded chunk for an active host-proxied `easydict.http.stream` call.
    func deliverHTTPStreamChunk(_ streamID: String, chunkBase64: String)

    /// Signals completion (or error) of an active host-proxied `easydict.http.stream` call.
    func finishHTTPStream(_ streamID: String, error: NSError?)
}

// MARK: - PluginHostXPCProtocol

/// Interface exported by the host `Easydict` app back to `PluginRunner.xpc`.
@objc(PluginHostXPCProtocol)
protocol PluginHostXPCProtocol {
    /// Performs a host-proxied HTTP request encoded as JSON `PluginHTTPRequest`.
    /// Replies with JSON-encoded `PluginHTTPResponse` or an `NSError`.
    func performHTTPRequest(
        _ requestID: String,
        payload requestData: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    )

    /// Starts a host-proxied streaming HTTP request encoded as JSON `PluginHTTPRequest`.
    /// Replies with JSON-encoded `PluginHTTPStreamMetadata` once headers arrive, while chunks
    /// are delivered via `deliverHTTPStreamChunk` / `finishHTTPStream`.
    func startHTTPStream(
        _ requestID: String,
        payload requestData: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    )

    /// Cancels an in-flight host-proxied HTTP request or HTTP stream.
    func cancelHTTPRequest(_ requestID: String)

    /// Delivers an incremental `PluginStreamChunk` yielded by a streaming `async function* translate`.
    func deliverTranslateStreamChunk(_ requestID: String, chunkData: Data)

    /// Computes a host-side digest or HMAC encoded as JSON `PluginCryptoRequest`.
    /// Replies with JSON-encoded `PluginCryptoResponse` or an `NSError`.
    func computeCrypto(
        _ requestID: String,
        payload requestData: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    )

    /// Forwards `console.log/info/warn/error` and `easydict.log` messages from the plugin to host logging.
    func logMessage(_ requestID: String, level: String, message: String)

    /// Reads a plugin's own Keychain secret when `permissions.secrets.allowDirectRead` was explicitly approved.
    func readSecret(_ requestID: String, key: String, withReply reply: @escaping (String?, NSError?) -> ())

    /// Executes an isolated per-plugin KV storage operation encoded as JSON `PluginStorageRequest`.
    func performStorageRequest(
        _ requestID: String,
        payload requestData: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    )

    /// Executes a permission-checked host capability encoded as JSON `PluginCapabilityRequest`.
    func performHostCapability(
        _ requestID: String,
        payload requestData: Data,
        withReply reply: @escaping (Data?, NSError?) -> ()
    )

    /// Acknowledges that the runner's JS execution queue has drained and released the context
    /// for `requestID`, allowing the host to clear any post-cancellation watchdog.
    func acknowledgeRequestFinished(_ requestID: String)
}

// MARK: - ResumeOnce

final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    // MARK: Lifecycle

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    // MARK: Internal

    func resume(returning value: Value) {
        lock.withLock { () -> CheckedContinuation<Value, Error>? in
            defer { continuation = nil }
            return continuation
        }?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.withLock { () -> CheckedContinuation<Value, Error>? in
            defer { continuation = nil }
            return continuation
        }?.resume(throwing: error)
    }

    // MARK: Private

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
}

// MARK: - LockedFlag

final class LockedFlag: @unchecked Sendable {
    var value = false
}
