//
//  PluginHTTPClient.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginHTTPTransportContext

struct PluginHTTPTransportContext: Sendable {
    // MARK: Lifecycle

    init(policy: PluginNetworkPolicy, maxResponseBytes: Int, sensitiveHeaders: Set<String> = []) {
        self.policy = policy
        self.maxResponseBytes = maxResponseBytes
        self.sensitiveHeaders = sensitiveHeaders
    }

    // MARK: Internal

    let policy: PluginNetworkPolicy
    let maxResponseBytes: Int
    let sensitiveHeaders: Set<String>
}

// MARK: - PluginHTTPTransport

/// Executes a validated `URLRequest` with an enforced response byte cap.
protocol PluginHTTPTransport: Sendable {
    func send(_ request: URLRequest, policy: PluginNetworkPolicy, maxResponseBytes: Int) async throws
        -> PluginHTTPResponse
    func send(_ request: URLRequest, context: PluginHTTPTransportContext) async throws -> PluginHTTPResponse

    func stream(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata

    func stream(
        _ request: URLRequest,
        context: PluginHTTPTransportContext,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata
}

extension PluginHTTPTransport {
    func send(_ request: URLRequest, context: PluginHTTPTransportContext) async throws -> PluginHTTPResponse {
        try await send(request, policy: context.policy, maxResponseBytes: context.maxResponseBytes)
    }

    func stream(
        _ request: URLRequest,
        context: PluginHTTPTransportContext,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata {
        try await stream(
            request,
            policy: context.policy,
            maxResponseBytes: context.maxResponseBytes,
            onHeaders: onHeaders,
            onChunk: onChunk
        )
    }

    func stream(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata {
        let response = try await send(request, policy: policy, maxResponseBytes: maxResponseBytes)
        let metadata = PluginHTTPStreamMetadata(
            status: response.status,
            statusText: response.statusText,
            url: response.url,
            headers: response.headers
        )
        onHeaders(metadata)
        if let bodyData = Data(base64Encoded: response.bodyBase64), !bodyData.isEmpty {
            onChunk(bodyData)
        }
        return metadata
    }
}

// MARK: - URLSessionPluginHTTPTransport

/// Ephemeral `URLSession` transport with no shared cookies/cache/credentials,
/// redirect policy enforcement, and streaming response size limiting.
final class URLSessionPluginHTTPTransport: PluginHTTPTransport, @unchecked Sendable {
    // MARK: Lifecycle

    init() {
        let config = Self.makeEphemeralConfiguration()
        self.configuration = config
        self.session = URLSession(configuration: config)
    }

    // MARK: Internal

    let configuration: URLSessionConfiguration

    static func makeEphemeralConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60
        return config
    }

    /// Returns the largest prefix length of `data` that does not split an incomplete trailing
    /// multi-byte UTF-8 sequence (e.g. a 3-byte CJK character straddling a 4 KB flush boundary).
    static func utf8SafePrefixLength(in data: Data) -> Int {
        let count = data.count
        guard count > 0 else { return 0 }

        // Inspect at most the last 3 bytes for a UTF-8 leading byte whose sequence is incomplete.
        let maxLookback = min(3, count)
        for offset in 1 ... maxLookback {
            let index = count - offset
            let byte = data[data.index(data.startIndex, offsetBy: index)]
            if (byte & 0x80) == 0 {
                // ASCII byte: everything up to the end is complete.
                return count
            }
            if (byte & 0xC0) != 0x80 {
                // Found a UTF-8 leading byte at `index`; compute expected sequence length.
                let expectedLength = if (byte & 0xE0) == 0xC0 {
                    2
                } else if (byte & 0xF0) == 0xE0 {
                    3
                } else if (byte & 0xF8) == 0xF0 {
                    4
                } else {
                    1
                }
                return offset < expectedLength ? index : count
            }
        }
        return count
    }

    func send(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int
    ) async throws
        -> PluginHTTPResponse {
        try await send(request, context: PluginHTTPTransportContext(policy: policy, maxResponseBytes: maxResponseBytes))
    }

    func send(_ request: URLRequest, context: PluginHTTPTransportContext) async throws -> PluginHTTPResponse {
        let policy = context.policy
        let maxResponseBytes = context.maxResponseBytes
        let delegate = RedirectPolicyDelegate(
            policy: policy,
            originalOrigin: request.url.flatMap(PluginNetworkPolicy.normalizedOrigin),
            sensitiveHeaders: context.sensitiveHeaders
        )
        let (asyncBytes, response) = try await session.bytes(for: request, delegate: delegate)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginError(code: .httpFailed, message: "Received non-HTTP response.")
        }

        if let finalURL = httpResponse.url {
            try policy.validate(url: finalURL, method: request.httpMethod ?? "GET")
        }

        if httpResponse.expectedContentLength > Int64(maxResponseBytes) {
            throw PluginError(
                code: .responseTooLarge,
                message: "Response exceeds maximum allowed size of \(maxResponseBytes) bytes."
            )
        }

        var buffer = Data()
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            if buffer.count >= maxResponseBytes {
                throw PluginError(
                    code: .responseTooLarge,
                    message: "Response exceeds maximum allowed size of \(maxResponseBytes) bytes."
                )
            }
            buffer.append(byte)
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            let lowerKey = String(describing: key).lowercased()
            if lowerKey == "set-cookie" { continue }
            responseHeaders[lowerKey] = String(describing: value)
        }

        return PluginHTTPResponse(
            status: httpResponse.statusCode,
            statusText: HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode),
            url: httpResponse.url?.absoluteString ?? request.url?.absoluteString ?? "",
            headers: responseHeaders,
            bodyBase64: buffer.base64EncodedString()
        )
    }

    func stream(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata {
        try await stream(
            request,
            context: PluginHTTPTransportContext(policy: policy, maxResponseBytes: maxResponseBytes),
            onHeaders: onHeaders,
            onChunk: onChunk
        )
    }

    func stream(
        _ request: URLRequest,
        context: PluginHTTPTransportContext,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> (),
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata {
        let policy = context.policy
        let maxResponseBytes = context.maxResponseBytes
        let delegate = RedirectPolicyDelegate(
            policy: policy,
            originalOrigin: request.url.flatMap(PluginNetworkPolicy.normalizedOrigin),
            sensitiveHeaders: context.sensitiveHeaders
        )
        let (asyncBytes, response) = try await session.bytes(for: request, delegate: delegate)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginError(code: .httpFailed, message: "Received non-HTTP response.")
        }

        if let finalURL = httpResponse.url {
            try policy.validate(url: finalURL, method: request.httpMethod ?? "GET")
        }

        let statusText = HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            throw PluginError(
                code: .httpFailed,
                message: "HTTP stream failed with status \(httpResponse.statusCode) (\(statusText))."
            )
        }

        if httpResponse.expectedContentLength > Int64(maxResponseBytes) {
            throw PluginError(
                code: .responseTooLarge,
                message: "Response exceeds maximum allowed size of \(maxResponseBytes) bytes."
            )
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            let lowerKey = String(describing: key).lowercased()
            if lowerKey == "set-cookie" { continue }
            responseHeaders[lowerKey] = String(describing: value)
        }

        let metadata = PluginHTTPStreamMetadata(
            status: httpResponse.statusCode,
            statusText: statusText,
            url: httpResponse.url?.absoluteString ?? request.url?.absoluteString ?? "",
            headers: responseHeaders
        )
        onHeaders(metadata)

        var totalBytes = 0
        var chunkBuffer = Data()
        let flushThreshold = 4096

        for try await byte in asyncBytes {
            try Task.checkCancellation()
            totalBytes += 1
            if totalBytes > maxResponseBytes {
                throw PluginError(
                    code: .responseTooLarge,
                    message: "Streaming response exceeds maximum allowed size of \(maxResponseBytes) bytes."
                )
            }
            chunkBuffer.append(byte)
            // Flush on newline boundaries (for SSE / NDJSON) or when chunk buffer reaches 4 KB,
            // keeping any trailing incomplete multi-byte UTF-8 sequence buffered for the next chunk.
            if byte == 0x0A {
                onChunk(chunkBuffer)
                chunkBuffer.removeAll(keepingCapacity: true)
            } else if chunkBuffer.count >= flushThreshold {
                let safePrefixCount = Self.utf8SafePrefixLength(in: chunkBuffer)
                if safePrefixCount > 0 {
                    let prefix = chunkBuffer.prefix(safePrefixCount)
                    onChunk(Data(prefix))
                    chunkBuffer.removeFirst(safePrefixCount)
                }
            }
        }

        if !chunkBuffer.isEmpty {
            onChunk(chunkBuffer)
        }

        return metadata
    }

    // MARK: Private

    private let session: URLSession
}

// MARK: - RedirectPolicyDelegate

final class RedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        policy: PluginNetworkPolicy,
        originalOrigin: String?,
        sensitiveHeaders: Set<String> = []
    ) {
        self.policy = policy
        self.originalOrigin = originalOrigin
        var lowercased = Set(sensitiveHeaders.map { $0.lowercased() })
        lowercased.insert("authorization")
        self.sensitiveHeaderNamesLowercased = lowercased
    }

    // MARK: Internal

    func sanitizedRedirectRequest(for request: URLRequest) throws -> URLRequest {
        guard let targetURL = request.url else {
            throw PluginError(code: .httpBlocked, message: "Redirect target URL is missing.")
        }
        try policy.validate(url: targetURL, method: request.httpMethod ?? "GET")
        try policy.validateResolvedDestination(for: targetURL)
        var sanitized = request
        let newOrigin = PluginNetworkPolicy.normalizedOrigin(for: targetURL)
        if newOrigin != originalOrigin {
            let headerKeys = Array((sanitized.allHTTPHeaderFields ?? [:]).keys)
            for key in headerKeys where sensitiveHeaderNamesLowercased.contains(key.lowercased()) {
                sanitized.setValue(nil, forHTTPHeaderField: key)
            }
            // Always explicitly clear Authorization as a belt-and-suspenders guard.
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return sanitized
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> ()
    ) {
        do {
            let sanitized = try sanitizedRedirectRequest(for: request)
            completionHandler(sanitized)
        } catch {
            task.cancel()
            completionHandler(nil)
        }
    }

    // MARK: Private

    private let policy: PluginNetworkPolicy
    private let originalOrigin: String?
    private let sensitiveHeaderNamesLowercased: Set<String>
}

// MARK: - PluginHTTPClient

/// Host-side HTTP proxy that enforces network policies, injects credentials,
/// caps response sizes, and tracks in-flight tasks for cancellation.
final class PluginHTTPClient: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        credentialStore: PluginCredentialStore = PluginCredentialStore(),
        secretStore: PluginSecretStoring? = nil,
        transport: PluginHTTPTransport = URLSessionPluginHTTPTransport(),
        maxResponseBytes: Int = PluginXPCConstants.maxHTTPResponseBytes,
        defaultTimeoutSeconds: TimeInterval = PluginXPCConstants.defaultTimeoutSeconds
    ) {
        self.credentialStore = credentialStore
        self.secretStore = secretStore
        self.transport = transport
        self.maxResponseBytes = maxResponseBytes
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
    }

    // MARK: Internal

    let credentialStore: PluginCredentialStore
    let secretStore: PluginSecretStoring?

    static func sanitizePublicURL(
        _ urlString: String,
        removingQueryParams queryParamNames: Set<String>,
        redactingSecrets secrets: [String]
    )
        -> String {
        var result = urlString
        if !queryParamNames.isEmpty,
           var components = URLComponents(string: result),
           let items = components.queryItems {
            let filtered = items.filter { !queryParamNames.contains($0.name) }
            components.queryItems = filtered.isEmpty ? nil : filtered
            if let sanitized = components.string {
                result = sanitized
            }
        }
        return redactSecrets(secrets, in: result)
    }

    static func sanitizeErrorMessage(
        _ message: String,
        removingQueryParams queryParamNames: Set<String>,
        redactingSecrets secrets: [String]
    )
        -> String {
        var sanitized = message
        if !queryParamNames.isEmpty,
           let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let matches = detector.matches(
                in: sanitized,
                options: [],
                range: NSRange(sanitized.startIndex..., in: sanitized)
            )
            for match in matches.reversed() {
                guard let range = Range(match.range, in: sanitized) else { continue }
                let rawURL = String(sanitized[range])
                let cleaned = sanitizePublicURL(
                    rawURL,
                    removingQueryParams: queryParamNames,
                    redactingSecrets: secrets
                )
                sanitized.replaceSubrange(range, with: cleaned)
            }
        }
        return redactSecrets(secrets, in: sanitized)
    }

    static func sanitizeResponseHeaders(_ headers: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]
        for (key, value) in headers where key.lowercased() != "set-cookie" {
            sanitized[key] = value
        }
        return sanitized
    }

    func perform(
        _ request: PluginHTTPRequest,
        policy: PluginNetworkPolicy
    ) async throws
        -> PluginHTTPResponse {
        let prepared = try buildValidatedURLRequest(for: request, policy: policy)

        let maxBytes = maxResponseBytes
        let activeTransport = transport
        let transportContext = PluginHTTPTransportContext(
            policy: policy,
            maxResponseBytes: maxBytes,
            sensitiveHeaders: prepared.injectedHeaders
        )
        let task = Task<PluginHTTPResponse, Error> {
            let response = try await activeTransport.send(prepared.urlRequest, context: transportContext)
            let decodedBodySize = Data(base64Encoded: response.bodyBase64)?.count ?? 0
            if decodedBodySize > maxBytes {
                throw PluginError(
                    code: .responseTooLarge,
                    message: "Response exceeds maximum allowed size of \(maxBytes) bytes."
                )
            }
            return PluginHTTPResponse(
                status: response.status,
                statusText: response.statusText,
                url: Self.sanitizePublicURL(
                    response.url,
                    removingQueryParams: prepared.injectedQueryParams,
                    redactingSecrets: prepared.injectedSecrets
                ),
                headers: Self.sanitizeResponseHeaders(response.headers),
                bodyBase64: response.bodyBase64
            )
        }

        tasksLock.withLock {
            inFlightTasks[request.requestID] = task
        }

        defer {
            tasksLock.withLock {
                _ = inFlightTasks.removeValue(forKey: request.requestID)
            }
        }

        return try await withTaskCancellationHandler {
            do {
                return try await task.value
            } catch is CancellationError {
                throw PluginError(code: .cancelled, message: "HTTP request was cancelled.")
            } catch let error as PluginError {
                throw PluginError(
                    code: error.code,
                    message: Self.sanitizeErrorMessage(
                        error.message,
                        removingQueryParams: prepared.injectedQueryParams,
                        redactingSecrets: prepared.injectedSecrets
                    )
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                    throw PluginError(code: .cancelled, message: "HTTP request was cancelled.")
                }
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorTimedOut {
                    throw PluginError(code: .timeout, message: "HTTP request timed out.")
                }
                throw PluginError(
                    code: .httpFailed,
                    message: Self.sanitizeErrorMessage(
                        error.localizedDescription,
                        removingQueryParams: prepared.injectedQueryParams,
                        redactingSecrets: prepared.injectedSecrets
                    )
                )
            }
        } onCancel: {
            task.cancel()
        }
    }

    func performStream(
        _ request: PluginHTTPRequest,
        policy: PluginNetworkPolicy,
        onHeaders: @escaping @Sendable (PluginHTTPStreamMetadata) -> () = { _ in },
        onChunk: @escaping @Sendable (Data) -> ()
    ) async throws
        -> PluginHTTPStreamMetadata {
        let prepared = try buildValidatedURLRequest(for: request, policy: policy)
        let maxBytes = maxResponseBytes
        let activeTransport = transport

        let sanitizeMetadata: @Sendable (PluginHTTPStreamMetadata) -> PluginHTTPStreamMetadata = { metadata in
            PluginHTTPStreamMetadata(
                status: metadata.status,
                statusText: metadata.statusText,
                url: Self.sanitizePublicURL(
                    metadata.url,
                    removingQueryParams: prepared.injectedQueryParams,
                    redactingSecrets: prepared.injectedSecrets
                ),
                headers: Self.sanitizeResponseHeaders(metadata.headers)
            )
        }

        let transportContext = PluginHTTPTransportContext(
            policy: policy,
            maxResponseBytes: maxBytes,
            sensitiveHeaders: prepared.injectedHeaders
        )
        let task = Task<PluginHTTPStreamMetadata, Error> {
            let metadata = try await activeTransport.stream(
                prepared.urlRequest,
                context: transportContext,
                onHeaders: { rawMetadata in
                    guard (200 ..< 300).contains(rawMetadata.status) else { return }
                    onHeaders(sanitizeMetadata(rawMetadata))
                },
                onChunk: onChunk
            )
            guard (200 ..< 300).contains(metadata.status) else {
                throw PluginError(
                    code: .httpFailed,
                    message: "HTTP stream failed with status \(metadata.status) (\(metadata.statusText))."
                )
            }
            return sanitizeMetadata(metadata)
        }

        tasksLock.withLock {
            inFlightStreamTasks[request.requestID] = task
        }

        defer {
            tasksLock.withLock {
                _ = inFlightStreamTasks.removeValue(forKey: request.requestID)
            }
        }

        return try await withTaskCancellationHandler {
            do {
                return try await task.value
            } catch is CancellationError {
                throw PluginError(code: .cancelled, message: "HTTP stream was cancelled.")
            } catch let error as PluginError {
                throw PluginError(
                    code: error.code,
                    message: Self.sanitizeErrorMessage(
                        error.message,
                        removingQueryParams: prepared.injectedQueryParams,
                        redactingSecrets: prepared.injectedSecrets
                    )
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                    throw PluginError(code: .cancelled, message: "HTTP stream was cancelled.")
                }
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorTimedOut {
                    throw PluginError(code: .timeout, message: "HTTP stream timed out.")
                }
                throw PluginError(
                    code: .httpFailed,
                    message: Self.sanitizeErrorMessage(
                        error.localizedDescription,
                        removingQueryParams: prepared.injectedQueryParams,
                        redactingSecrets: prepared.injectedSecrets
                    )
                )
            }
        } onCancel: {
            task.cancel()
        }
    }

    func cancel(requestID: String) {
        let (task, streamTask) = tasksLock.withLock {
            (
                inFlightTasks.removeValue(forKey: requestID),
                inFlightStreamTasks.removeValue(forKey: requestID)
            )
        }
        task?.cancel()
        streamTask?.cancel()
    }

    // MARK: Private

    private struct InjectedAuthTracking {
        var headers: Set<String> = []
        var queryParams: Set<String> = []
        var secrets: [String] = []
    }

    private struct PreparedRequest: Sendable {
        let urlRequest: URLRequest
        let injectedHeaders: Set<String>
        let injectedQueryParams: Set<String>
        let injectedSecrets: [String]
    }

    private let transport: PluginHTTPTransport
    private let maxResponseBytes: Int
    private let defaultTimeoutSeconds: TimeInterval

    private let tasksLock = NSLock()
    private var inFlightTasks: [String: Task<PluginHTTPResponse, Error>] = [:]
    private var inFlightStreamTasks: [String: Task<PluginHTTPStreamMetadata, Error>] = [:]

    private static func redactSecrets(_ secrets: [String], in text: String) -> String {
        var result = text
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "[REDACTED]")
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               encoded != secret {
                result = result.replacingOccurrences(of: encoded, with: "[REDACTED]")
            }
        }
        return result
    }

    private func buildValidatedURLRequest(
        for request: PluginHTTPRequest,
        policy: PluginNetworkPolicy
    ) throws
        -> PreparedRequest {
        guard var url = URL(string: request.url) else {
            throw PluginError(code: .httpBlocked, message: "Malformed request URL: \(request.url)")
        }

        try policy.validate(url: url, method: request.method)
        try policy.validateResolvedDestination(for: url)

        var headers = request.headers
        var tracking = InjectedAuthTracking()

        if let auth = request.auth {
            try injectFetchAuth(
                pluginID: request.pluginID,
                auth: auth,
                url: &url,
                headers: &headers,
                tracking: &tracking
            )
            try revalidateAfterInjection(url: url, method: request.method, policy: policy, tracking: tracking)
        } else if let credentialID = request.credentialID {
            try injectCredential(
                pluginID: request.pluginID,
                credentialID: credentialID,
                url: &url,
                headers: &headers,
                tracking: &tracking
            )
            try revalidateAfterInjection(url: url, method: request.method, policy: policy, tracking: tracking)
        }

        let clampedTimeout = min(max(request.timeoutSeconds ?? defaultTimeoutSeconds, 1), 60)
        var urlRequest = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: clampedTimeout
        )
        urlRequest.httpMethod = request.method.uppercased()
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let bodyBase64 = request.bodyBase64 {
            urlRequest.httpBody = Data(base64Encoded: bodyBase64)
        }
        return PreparedRequest(
            urlRequest: urlRequest,
            injectedHeaders: tracking.headers,
            injectedQueryParams: tracking.queryParams,
            injectedSecrets: tracking.secrets
        )
    }

    private func revalidateAfterInjection(
        url: URL,
        method: String,
        policy: PluginNetworkPolicy,
        tracking: InjectedAuthTracking
    ) throws {
        do {
            try policy.validate(url: url, method: method)
        } catch let error as PluginError {
            throw PluginError(
                code: error.code,
                message: Self.sanitizeErrorMessage(
                    error.message,
                    removingQueryParams: tracking.queryParams,
                    redactingSecrets: tracking.secrets
                )
            )
        }
    }

    private func injectCredential(
        pluginID: String,
        credentialID: String,
        url: inout URL,
        headers: inout [String: String],
        tracking: inout InjectedAuthTracking
    ) throws {
        guard let credential = credentialStore.credential(pluginID: pluginID, credentialID: credentialID) else {
            throw PluginError(code: .httpBlocked, message: "Credential '\(credentialID)' is not configured.")
        }

        let requestOrigin = PluginNetworkPolicy.normalizedOrigin(for: url)
        func validateOrigin(_ allowedOrigin: String) throws {
            guard let allowedURL = URL(string: allowedOrigin),
                  let normalizedAllowed = PluginNetworkPolicy.normalizedOrigin(for: allowedURL),
                  normalizedAllowed == requestOrigin
            else {
                throw PluginError(
                    code: .httpBlocked,
                    message: "Credential '\(credentialID)' is not authorized for origin \(requestOrigin ?? "unknown")."
                )
            }
        }

        switch credential {
        case let .bearer(token, allowedOrigin):
            try validateOrigin(allowedOrigin)
            headers["Authorization"] = "Bearer \(token)"
            tracking.headers.insert("Authorization")
            tracking.secrets.append(token)
        case let .header(name, value, allowedOrigin):
            try validateOrigin(allowedOrigin)
            headers[name] = value
            tracking.headers.insert(name)
            tracking.secrets.append(value)
        case let .query(name, value, allowedOrigin):
            try validateOrigin(allowedOrigin)
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw PluginError(code: .httpBlocked, message: "Unable to inject query credential into URL.")
            }
            var items = components.queryItems ?? []
            items.removeAll { $0.name == name }
            items.append(URLQueryItem(name: name, value: value))
            components.queryItems = items
            guard let updatedURL = components.url else {
                throw PluginError(code: .httpBlocked, message: "Failed to build URL with query credential.")
            }
            url = updatedURL
            tracking.queryParams.insert(name)
            tracking.secrets.append(value)
        case .secret:
            throw PluginError(
                code: .httpBlocked,
                message: "Signing secret '\(credentialID)' cannot be injected directly into HTTP requests."
            )
        }
    }

    private func injectFetchAuth(
        pluginID: String,
        auth: PluginFetchAuth,
        url: inout URL,
        headers: inout [String: String],
        tracking: inout InjectedAuthTracking
    ) throws {
        guard let secretValue = try resolveSecretValue(pluginID: pluginID, key: auth.secret),
              !secretValue.isEmpty
        else {
            throw PluginError(code: .httpBlocked, message: "Secret '\(auth.secret)' is not configured.")
        }

        switch auth.type.lowercased() {
        case "bearer":
            headers["Authorization"] = "Bearer \(secretValue)"
            tracking.headers.insert("Authorization")
            tracking.secrets.append(secretValue)
        case "header":
            guard let headerName = auth.name, !headerName.isEmpty else {
                throw PluginError(code: .httpBlocked, message: "Header auth requires a non-empty header name.")
            }
            headers[headerName] = "\(auth.prefix ?? "")\(secretValue)"
            tracking.headers.insert(headerName)
            tracking.secrets.append(secretValue)
        case "query":
            guard let paramName = auth.name, !paramName.isEmpty else {
                throw PluginError(code: .httpBlocked, message: "Query auth requires a non-empty parameter name.")
            }
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw PluginError(code: .httpBlocked, message: "Unable to inject query auth into URL.")
            }
            var items = components.queryItems ?? []
            items.removeAll { $0.name == paramName }
            items.append(URLQueryItem(name: paramName, value: secretValue))
            components.queryItems = items
            guard let updatedURL = components.url else {
                throw PluginError(code: .httpBlocked, message: "Failed to build URL with query auth.")
            }
            url = updatedURL
            tracking.queryParams.insert(paramName)
            tracking.secrets.append(secretValue)
        default:
            throw PluginError(code: .httpBlocked, message: "Unsupported fetch auth type '\(auth.type)'.")
        }
    }

    private func resolveSecretValue(pluginID: String, key: String) throws -> String? {
        if let secretStore, let value = try secretStore.secret(pluginID: pluginID, key: key) {
            return value
        }
        if let credential = credentialStore.credential(pluginID: pluginID, credentialID: key) {
            switch credential {
            case let .secret(value): return value
            case let .bearer(token, _): return token
            case let .header(_, value, _), let .query(_, value, _): return value
            }
        }
        return nil
    }
}
