//
//  PluginJSRuntime.swift
//  PluginRunner
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import JavaScriptCore

// MARK: - PluginJSExecutionSession

/// Executes one plugin JS request inside an isolated `JSVirtualMachine` + `JSContext`
/// on a dedicated serial queue so async Promises, timers, and host-bridged `fetch` calls
/// drain deterministically.
final class PluginJSExecutionSession: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        request: PluginExecutionRequest,
        hostProxy: PluginHostXPCProtocol?
    ) {
        self.request = request
        self.hostProxy = hostProxy
        self.executionQueue = DispatchQueue(
            label: "com.izual.Easydict.PluginRunner.js.\(request.requestID)",
            qos: .userInitiated
        )
    }

    // MARK: Internal

    func start(completion: @escaping (Result<PluginTranslateResult, PluginError>) -> ()) {
        stateLock.withLock {
            self.completion = completion
        }

        executionQueue.async { [weak self] in
            self?.runOnJSQueue()
        }
    }

    func cancel() {
        let shouldCancel = stateLock.withLock { () -> Bool in
            if isFinished { return false }
            isCancelled = true
            return true
        }
        guard shouldCancel else { return }

        let activeFetchIDs = stateLock.withLock { () -> [String] in
            let ids = Array(inFlightHTTPRequestIDs)
            inFlightHTTPRequestIDs.removeAll()
            for item in timers.values {
                item.cancel()
            }
            timers.removeAll()
            return ids
        }

        for httpID in activeFetchIDs {
            hostProxy?.cancelHTTPRequest(httpID)
        }

        // Capture `self` strongly so dropping `activeSessions[requestID]` in RunnerMain
        // cannot skip dispatching JS `AbortSignal` before `finish` tears down `context`.
        executionQueue.async {
            self.context?.objectForKeyedSubscript("__pluginAbortController")?
                .invokeMethod("abort", withArguments: [])
        }

        finish(.failure(PluginError(code: .cancelled, message: "Plugin request was cancelled.")))
    }

    func deliverHTTPStreamChunk(streamID: String, chunkBase64: String) {
        executionQueue.async { [weak self] in
            guard let self, !self.stateLock.withLock({ self.isFinished || self.isCancelled }) else { return }
            let localID = streamID.components(separatedBy: "::").last ?? streamID
            context?.objectForKeyedSubscript("__deliverHTTPStreamChunk")?.call(withArguments: [localID, chunkBase64])
        }
    }

    func finishHTTPStream(streamID: String, error: NSError?) {
        stateLock.withLock {
            _ = inFlightHTTPRequestIDs.remove(streamID)
        }
        executionQueue.async { [weak self] in
            guard let self, !self.stateLock.withLock({ self.isFinished || self.isCancelled }) else { return }
            let localID = streamID.components(separatedBy: "::").last ?? streamID
            let errorMessage: Any = error?.localizedDescription ?? NSNull()
            context?.objectForKeyedSubscript("__finishHTTPStream")?.call(withArguments: [localID, errorMessage])
        }
    }

    // MARK: Private

    private let request: PluginExecutionRequest
    private let hostProxy: PluginHostXPCProtocol?
    private let executionQueue: DispatchQueue

    private let stateLock = NSLock()
    private var isFinished = false
    private var isCancelled = false
    private var completion: ((Result<PluginTranslateResult, PluginError>) -> ())?
    private var timers: [Int: DispatchWorkItem] = [:]
    private var inFlightHTTPRequestIDs: Set<String> = []
    private var context: JSContext?

    private func runOnJSQueue() {
        if stateLock.withLock({ isCancelled || isFinished }) {
            return
        }

        guard let vm = JSVirtualMachine(), let jsContext = JSContext(virtualMachine: vm) else {
            finish(.failure(PluginError(code: .scriptError, message: "Failed to initialize JavaScriptCore context.")))
            return
        }
        context = jsContext

        var unhandledException: String?
        jsContext.exceptionHandler = { _, exception in
            unhandledException = exception?.toString() ?? "Unknown JavaScript exception"
        }

        installNativeBridges(into: jsContext)
        jsContext.evaluateScript(PluginWebAPIBootstrap.script)
        if let exception = unhandledException {
            finish(.failure(PluginError(code: .scriptError, message: "Bootstrap failed: \(exception)")))
            return
        }

        configureHostNamespace(in: jsContext)

        jsContext.evaluateScript(request.script)
        if let exception = unhandledException {
            finish(.failure(PluginError(code: .scriptError, message: exception)))
            return
        }

        invokeEntryFunction(in: jsContext, unhandledException: &unhandledException)
    }

    private func invokeEntryFunction(in jsContext: JSContext, unhandledException: inout String?) {
        let onResolve: @convention(block) (JSValue) -> () = { [weak self] value in
            self?.handleResolvedValue(value)
        }
        let onReject: @convention(block) (JSValue) -> () = { [weak self] reason in
            let message = reason.toString() ?? "Promise rejected"
            self?.finish(.failure(PluginError(code: .scriptError, message: message)))
        }

        jsContext.setObject(onResolve, forKeyedSubscript: "__pluginResolve" as NSString)
        jsContext.setObject(onReject, forKeyedSubscript: "__pluginReject" as NSString)

        if request.executionKind == .action {
            invokeActionFunction(in: jsContext, unhandledException: &unhandledException)
            return
        }

        guard let queryJSONData = try? JSONEncoder().encode(request.query),
              let queryJSON = String(data: queryJSONData, encoding: .utf8)
        else {
            finish(.failure(PluginError(code: .invalidRequest, message: "Failed to serialize query.")))
            return
        }

        let invocationScript = """
        (function() {
            const fn = globalThis[\(jsonQuoted(request.functionName))];
            if (typeof fn !== 'function') {
                __pluginReject('Plugin entry function "' + \(jsonQuoted(request.functionName)) + '" is not defined.');
                return;
            }
            const controller = new AbortController();
            globalThis.__pluginAbortController = controller;
            const query = Object.assign(\(queryJSON), { signal: controller.signal });
            Promise.resolve().then(() => fn(query)).then(async (res) => {
                if (res !== null && res !== undefined && typeof res[Symbol.asyncIterator] === 'function') {
                    let accumulated = '';
                    let detectedLanguage = undefined;
                    let dictionary = undefined;
                        const iterator = res[Symbol.asyncIterator]();
                        while (true) {
                            const step = await iterator.next();
                            if (step.done) {
                                if (step.value && typeof step.value === 'object') {
                                    if (typeof step.value.text === 'string') accumulated = step.value.text;
                                    if (typeof step.value.detectedLanguage === 'string') detectedLanguage = step.value.detectedLanguage;
                                    if (step.value.dictionary) dictionary = step.value.dictionary;
                                }
                                break;
                            }
                            const chunk = step.value;
                            if (typeof chunk === 'string') {
                                accumulated += chunk;
                                __nativeEmitStreamChunk(JSON.stringify({ delta: chunk }));
                            } else if (chunk && typeof chunk === 'object') {
                                if (typeof chunk.delta === 'string') {
                                    accumulated += chunk.delta;
                                } else if (typeof chunk.text === 'string') {
                                    accumulated = chunk.text;
                                }
                                if (typeof chunk.detectedLanguage === 'string') {
                                    detectedLanguage = chunk.detectedLanguage;
                                }
                                if (chunk.dictionary) {
                                    dictionary = chunk.dictionary;
                                }
                                __nativeEmitStreamChunk(JSON.stringify({
                                    delta: typeof chunk.delta === 'string' ? chunk.delta : undefined,
                                    text: typeof chunk.text === 'string' ? chunk.text : undefined,
                                    detectedLanguage: typeof chunk.detectedLanguage === 'string' ? chunk.detectedLanguage : undefined,
                                    isFinished: typeof chunk.isFinished === 'boolean' ? chunk.isFinished : undefined,
                                }));
                            }
                        }
                        return { text: accumulated, detectedLanguage, dictionary };
                    }
                    return res;
            }).then(
                (res) => __pluginResolve(res),
                (err) => __pluginReject(err && err.message ? err.message : String(err))
            );
        })();
        """

        jsContext.evaluateScript(invocationScript)
        if let exception = unhandledException {
            finish(.failure(PluginError(code: .scriptError, message: exception)))
        }
    }

    private func invokeActionFunction(in jsContext: JSContext, unhandledException: inout String?) {
        let baseContext = request.actionContext ?? PluginActionContext(
            actionId: request.functionName,
            query: request.query
        )
        let contextPayload = PluginActionContext(
            actionId: baseContext.actionId ?? request.functionName,
            surface: baseContext.surface,
            query: baseContext.query,
            result: baseContext.result,
            queryType: baseContext.queryType,
            appLocale: baseContext.appLocale ?? request.env?.locale
        )
        guard let contextJSONData = try? JSONEncoder().encode(contextPayload),
              let contextJSON = String(data: contextJSONData, encoding: .utf8)
        else {
            finish(.failure(PluginError(code: .invalidRequest, message: "Failed to serialize action context.")))
            return
        }

        let invocationScript = """
        (function() {
            const fn = globalThis[\(jsonQuoted(request.functionName))];
            if (typeof fn !== 'function') {
                __pluginReject('Plugin action handler "' + \(jsonQuoted(request.functionName)) + '" is not defined.');
                return;
            }
            const controller = new AbortController();
            globalThis.__pluginAbortController = controller;
            const ctx = Object.assign(\(contextJSON), { signal: controller.signal });
            Promise.resolve().then(() => fn(ctx)).then(
                (res) => {
                    if (res === undefined || res === null) {
                        __pluginResolve({ text: '' });
                    } else if (typeof res === 'string') {
                        __pluginResolve({ text: res });
                    } else if (typeof res === 'object' && typeof res.message === 'string') {
                        __pluginResolve({ text: res.message });
                    } else if (typeof res === 'object' && typeof res.text === 'string') {
                        __pluginResolve(res);
                    } else {
                        __pluginResolve({ text: '' });
                    }
                },
                (err) => __pluginReject(err && err.message ? err.message : String(err))
            );
        })();
        """

        jsContext.evaluateScript(invocationScript)
        if let exception = unhandledException {
            finish(.failure(PluginError(code: .scriptError, message: exception)))
        }
    }

    private func handleResolvedValue(_ value: JSValue) {
        if value.isUndefined || value.isNull {
            finish(.failure(PluginError(code: .invalidResult, message: "Plugin returned null or undefined.")))
            return
        }

        guard let jsonString = context?.objectForKeyedSubscript("JSON")?
            .invokeMethod("stringify", withArguments: [value])?
            .toString(),
            let data = jsonString.data(using: .utf8)
        else {
            finish(.failure(PluginError(code: .invalidResult, message: "Plugin result is not JSON-serializable.")))
            return
        }

        do {
            let decoded = try JSONDecoder().decode(PluginTranslateResult.self, from: data)
            finish(.success(decoded))
        } catch {
            finish(.failure(PluginError(code: .invalidResult, message: "Invalid translate result: \(error)")))
        }
    }

    private func finish(_ result: Result<PluginTranslateResult, PluginError>) {
        let handler: ((Result<PluginTranslateResult, PluginError>) -> ())? = stateLock.withLock {
            guard !isFinished else { return nil }
            isFinished = true
            for item in timers.values {
                item.cancel()
            }
            timers.removeAll()
            inFlightHTTPRequestIDs.removeAll()
            let cb = completion
            completion = nil
            return cb
        }

        let requestID = request.requestID
        let proxy = hostProxy
        // Resolving a promise does not end the current JS turn. Keep the host
        // watchdog armed until this queue actually gets to tear down the context.
        executionQueue.async {
            self.context = nil
            handler?(result)
            proxy?.acknowledgeRequestFinished(requestID)
        }
    }

    private func jsonQuoted(_ string: String) -> String {
        guard let data = try? JSONEncoder().encode(string),
              let encoded = String(data: data, encoding: .utf8)
        else {
            return "\"\""
        }
        return encoded
    }
}

// MARK: - Native Bridges

extension PluginJSExecutionSession {
    private func installNativeBridges(into jsContext: JSContext) {
        installLoggingAndEncodingBridges(into: jsContext)
        installURLAndTimerBridges(into: jsContext)
        installHostProxyBridges(into: jsContext)
    }

    private func installLoggingAndEncodingBridges(into jsContext: JSContext) {
        let parentRequestID = request.requestID
        let hostLog: @convention(block) (String, String) -> () = { [weak self] level, message in
            self?.hostProxy?.logMessage(parentRequestID, level: level, message: message)
        }
        jsContext.setObject(hostLog, forKeyedSubscript: "__hostLog" as NSString)

        let nativeBtoa: @convention(block) (String) -> String? = { input in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(input.utf16.count)
            for scalar in input.unicodeScalars {
                guard scalar.value <= 0xFF else { return nil }
                bytes.append(UInt8(scalar.value))
            }
            return Data(bytes).base64EncodedString()
        }
        jsContext.setObject(nativeBtoa, forKeyedSubscript: "__nativeBtoa" as NSString)

        let nativeAtob: @convention(block) (String) -> String? = { input in
            let cleaned = input.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            guard let data = Data(base64Encoded: cleaned) else { return nil }
            return String(data.map { Character(UnicodeScalar($0)) })
        }
        jsContext.setObject(nativeAtob, forKeyedSubscript: "__nativeAtob" as NSString)

        let utf8Encode: @convention(block) (String) -> [Int] = { input in
            Array(input.utf8).map { Int($0) }
        }
        jsContext.setObject(utf8Encode, forKeyedSubscript: "__nativeUTF8Encode" as NSString)

        let utf8Decode: @convention(block) ([NSNumber]) -> String = { numbers in
            let bytes = numbers.map { UInt8(truncating: $0) }
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
        jsContext.setObject(utf8Decode, forKeyedSubscript: "__nativeUTF8Decode" as NSString)

        let base64ToBytes: @convention(block) (String) -> [Int] = { base64 in
            guard let data = Data(base64Encoded: base64) else { return [] }
            return data.map { Int($0) }
        }
        jsContext.setObject(base64ToBytes, forKeyedSubscript: "__nativeBase64ToBytes" as NSString)

        let bytesToBase64: @convention(block) ([NSNumber]) -> String = { numbers in
            let bytes = numbers.map { UInt8(truncating: $0) }
            return Data(bytes).base64EncodedString()
        }
        jsContext.setObject(bytesToBase64, forKeyedSubscript: "__nativeBytesToBase64" as NSString)
    }

    private func installURLAndTimerBridges(into jsContext: JSContext) {
        let parseURL: @convention(block) (String, String?) -> [String: String]? = { rawURL, rawBase in
            let resolvedURL: URL?
            if let rawBase, let baseURL = URL(string: rawBase) {
                resolvedURL = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL
            } else {
                resolvedURL = URL(string: rawURL)
            }
            guard let url = resolvedURL,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host
            else {
                return nil
            }
            let pathname = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            let search = components.percentEncodedQuery.map { "?\($0)" } ?? ""
            let hash = components.percentEncodedFragment.map { "#\($0)" } ?? ""
            let port = components.port.map(String.init) ?? ""
            return [
                "protocol": "\(scheme):", "hostname": host, "port": port,
                "pathname": pathname, "search": search, "hash": hash,
            ]
        }
        jsContext.setObject(parseURL, forKeyedSubscript: "__nativeParseURL" as NSString)

        let nativeSetTimeout: @convention(block) (Int, Double) -> () = { [weak self] timerID, delayMs in
            guard let self else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let active = stateLock.withLock { () -> Bool in
                    self.timers.removeValue(forKey: timerID)
                    return !self.isFinished && !self.isCancelled
                }
                guard active else { return }
                context?.objectForKeyedSubscript("__dispatchTimer")?.call(withArguments: [timerID])
            }
            let shouldSchedule = stateLock.withLock { () -> Bool in
                guard !self.isFinished, !self.isCancelled else { return false }
                self.timers[timerID] = item
                return true
            }
            if shouldSchedule {
                executionQueue.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs)), execute: item)
            }
        }
        jsContext.setObject(nativeSetTimeout, forKeyedSubscript: "__nativeSetTimeout" as NSString)

        let nativeClearTimeout: @convention(block) (Int) -> () = { [weak self] timerID in
            self?.stateLock.withLock {
                self?.timers.removeValue(forKey: timerID)?.cancel()
            }
        }
        jsContext.setObject(nativeClearTimeout, forKeyedSubscript: "__nativeClearTimeout" as NSString)
    }

    private func installHostProxyBridges(into jsContext: JSContext) {
        let pluginID = request.pluginID
        let parentRequestID = request.requestID

        let nativeFetch: @convention(block) (String, [String: Any]) -> () = { [weak self] fetchID, options in
            guard let self else { return }
            let httpRequestID = "\(parentRequestID)::\(fetchID)"
            let authDict = options["auth"] as? [String: Any]
            let fetchAuth: PluginFetchAuth? = authDict.flatMap { dict in
                guard let type = dict["type"] as? String, !type.isEmpty,
                      let secret = dict["secret"] as? String, !secret.isEmpty
                else {
                    return nil
                }
                return PluginFetchAuth(
                    type: type,
                    secret: secret,
                    name: dict["name"] as? String,
                    prefix: dict["prefix"] as? String
                )
            }
            let httpRequest = PluginHTTPRequest(
                requestID: httpRequestID,
                pluginID: pluginID,
                url: options["url"] as? String ?? "",
                method: options["method"] as? String ?? "GET",
                headers: options["headers"] as? [String: String] ?? [:],
                bodyBase64: options["bodyBase64"] as? String,
                timeoutSeconds: options["timeoutSeconds"] as? Double,
                credentialID: options["credentialID"] as? String,
                auth: fetchAuth
            )

            guard let hostProxy = hostProxy else {
                rejectFetchOnJSQueue(fetchID: fetchID, message: "Host proxy unavailable.")
                return
            }

            guard let payloadData = try? JSONEncoder().encode(httpRequest) else {
                rejectFetchOnJSQueue(fetchID: fetchID, message: "Failed to encode HTTP request.")
                return
            }

            let tracked = stateLock.withLock { () -> Bool in
                guard !self.isFinished, !self.isCancelled else { return false }
                self.inFlightHTTPRequestIDs.insert(httpRequestID)
                return true
            }
            guard tracked else { return }

            hostProxy.performHTTPRequest(parentRequestID, payload: payloadData) { [weak self] responseData, error in
                guard let self else { return }
                let stillActive = stateLock.withLock { () -> Bool in
                    self.inFlightHTTPRequestIDs.remove(httpRequestID)
                    return !self.isFinished && !self.isCancelled
                }
                guard stillActive else { return }

                if let error {
                    rejectFetchOnJSQueue(fetchID: fetchID, message: error.localizedDescription)
                    return
                }
                guard let responseData,
                      let decoded = try? JSONDecoder().decode(PluginHTTPResponse.self, from: responseData)
                else {
                    rejectFetchOnJSQueue(fetchID: fetchID, message: "Invalid HTTP response from host.")
                    return
                }
                resolveFetchOnJSQueue(fetchID: fetchID, response: decoded)
            }
        }
        jsContext.setObject(nativeFetch, forKeyedSubscript: "__nativeFetch" as NSString)

        let nativeCancelFetch: @convention(block) (String) -> () = { [weak self] fetchID in
            guard let self else { return }
            let httpRequestID = "\(parentRequestID)::\(fetchID)"
            stateLock.withLock {
                _ = self.inFlightHTTPRequestIDs.remove(httpRequestID)
            }
            hostProxy?.cancelHTTPRequest(httpRequestID)
        }
        jsContext.setObject(nativeCancelFetch, forKeyedSubscript: "__nativeCancelFetch" as NSString)
        installCryptoBridge(into: jsContext)
        installSecretBridge(into: jsContext)
        installStreamBridge(into: jsContext)
        installStorageAndCapabilityBridges(into: jsContext)
    }

    private func installCryptoBridge(into jsContext: JSContext) {
        let pluginID = request.pluginID
        let parentRequestID = request.requestID
        let nativeCrypto: @convention(block) (String, [String: Any]) -> () = { [weak self] cryptoID, options in
            guard let self else { return }
            guard let hostProxy else {
                rejectCryptoOnJSQueue(cryptoID: cryptoID, message: "Host proxy unavailable.")
                return
            }
            let parsedParts: [PluginHashInputPart]?
            do {
                parsedParts = try Self.parseHashInputParts(options["inputParts"])
            } catch {
                rejectCryptoOnJSQueue(cryptoID: cryptoID, message: error.localizedDescription)
                return
            }
            let cryptoRequest = PluginCryptoRequest(
                pluginID: pluginID,
                algorithm: options["algorithm"] as? String ?? "",
                dataBase64: options["dataBase64"] as? String ?? "",
                inputParts: parsedParts,
                keyCredentialID: options["keyCredentialID"] as? String,
                keyUTF8: options["keyUTF8"] as? String,
                outputEncoding: options["outputEncoding"] as? String ?? "hex"
            )
            guard let payloadData = try? JSONEncoder().encode(cryptoRequest) else {
                rejectCryptoOnJSQueue(cryptoID: cryptoID, message: "Failed to encode crypto request.")
                return
            }
            hostProxy.computeCrypto(parentRequestID, payload: payloadData) { [weak self] responseData, error in
                guard let self else { return }
                if let error {
                    rejectCryptoOnJSQueue(cryptoID: cryptoID, message: error.localizedDescription)
                    return
                }
                guard let responseData,
                      let decoded = try? JSONDecoder().decode(PluginCryptoResponse.self, from: responseData)
                else {
                    rejectCryptoOnJSQueue(cryptoID: cryptoID, message: "Invalid crypto response from host.")
                    return
                }
                resolveCryptoOnJSQueue(cryptoID: cryptoID, digest: decoded.digest)
            }
        }
        jsContext.setObject(nativeCrypto, forKeyedSubscript: "__nativeCrypto" as NSString)
    }

    private static func parseHashInputParts(_ raw: Any?) throws -> [PluginHashInputPart]? {
        guard let rawParts = raw as? [[String: Any]] else { return nil }
        return try rawParts.map { item in
            guard let type = item["type"] as? String, let value = item["value"] as? String else {
                throw PluginError(code: .cryptoError, message: "Invalid crypto input part.")
            }
            if type == "text" { return .text(value) }
            if type == "secretRef" { return .secretRef(value) }
            throw PluginError(code: .cryptoError, message: "Unsupported crypto input part '\(type)'.")
        }
    }

    private func installStreamBridge(into jsContext: JSContext) {
        let pluginID = request.pluginID
        let parentRequestID = request.requestID

        let nativeEmitStreamChunk: @convention(block) (String) -> () = { [weak self] chunkJSON in
            guard let self, let data = chunkJSON.data(using: .utf8) else { return }
            hostProxy?.deliverTranslateStreamChunk(parentRequestID, chunkData: data)
        }
        jsContext.setObject(nativeEmitStreamChunk, forKeyedSubscript: "__nativeEmitStreamChunk" as NSString)

        let nativeStartHTTPStream: @convention(block) (String, [String: Any]) -> () = { [weak self] localID, options in
            guard let self else { return }
            let httpStreamID = "\(parentRequestID)::\(localID)"
            let authDict = options["auth"] as? [String: Any]
            let fetchAuth: PluginFetchAuth? = authDict.flatMap { dict in
                guard let type = dict["type"] as? String, !type.isEmpty,
                      let secret = dict["secret"] as? String, !secret.isEmpty
                else {
                    return nil
                }
                return PluginFetchAuth(
                    type: type,
                    secret: secret,
                    name: dict["name"] as? String,
                    prefix: dict["prefix"] as? String
                )
            }
            let httpRequest = PluginHTTPRequest(
                requestID: httpStreamID,
                pluginID: pluginID,
                url: options["url"] as? String ?? "",
                method: options["method"] as? String ?? "GET",
                headers: options["headers"] as? [String: String] ?? [:],
                bodyBase64: options["bodyBase64"] as? String,
                timeoutSeconds: options["timeoutSeconds"] as? Double,
                credentialID: options["credentialID"] as? String,
                auth: fetchAuth
            )

            guard let hostProxy else {
                rejectHTTPStreamOnJSQueue(localID: localID, message: "Host proxy unavailable.")
                return
            }
            guard let payloadData = try? JSONEncoder().encode(httpRequest) else {
                rejectHTTPStreamOnJSQueue(localID: localID, message: "Failed to encode HTTP stream request.")
                return
            }

            let tracked = stateLock.withLock { () -> Bool in
                guard !self.isFinished, !self.isCancelled else { return false }
                self.inFlightHTTPRequestIDs.insert(httpStreamID)
                return true
            }
            guard tracked else { return }

            hostProxy.startHTTPStream(parentRequestID, payload: payloadData) { [weak self] metadataData, error in
                guard let self else { return }
                let stillActive = stateLock.withLock { () -> Bool in
                    if error != nil {
                        self.inFlightHTTPRequestIDs.remove(httpStreamID)
                    }
                    return !self.isFinished && !self.isCancelled
                }
                guard stillActive else { return }

                if let error {
                    rejectHTTPStreamOnJSQueue(localID: localID, message: error.localizedDescription)
                    return
                }
                guard let metadataData,
                      let decoded = try? JSONDecoder().decode(PluginHTTPStreamMetadata.self, from: metadataData)
                else {
                    stateLock.withLock { _ = self.inFlightHTTPRequestIDs.remove(httpStreamID) }
                    rejectHTTPStreamOnJSQueue(localID: localID, message: "Invalid HTTP stream metadata from host.")
                    return
                }
                resolveHTTPStreamOnJSQueue(localID: localID, metadata: decoded)
            }
        }
        jsContext.setObject(nativeStartHTTPStream, forKeyedSubscript: "__nativeStartHTTPStream" as NSString)
    }

    private func installStorageAndCapabilityBridges(into jsContext: JSContext) {
        let pluginID = request.pluginID
        let parentRequestID = request.requestID

        let nativeStorage: @convention(block) (String, String, String?, String?)
            -> () = { [weak self] callID, operationRaw, key, jsonValue in
                guard let self else { return }
                guard let hostProxy else {
                    rejectStorageOnJSQueue(callID: callID, message: "Host proxy unavailable.")
                    return
                }
                guard let operation = PluginStorageOperation(rawValue: operationRaw) else {
                    rejectStorageOnJSQueue(callID: callID, message: "Invalid storage operation '\(operationRaw)'.")
                    return
                }
                let storageReq = PluginStorageRequest(
                    pluginID: pluginID,
                    operation: operation,
                    key: key,
                    jsonValue: jsonValue
                )
                guard let payloadData = try? JSONEncoder().encode(storageReq) else {
                    rejectStorageOnJSQueue(callID: callID, message: "Failed to encode storage request.")
                    return
                }
                hostProxy
                    .performStorageRequest(parentRequestID, payload: payloadData) { [weak self] responseData, error in
                        guard let self else { return }
                        if let error {
                            rejectStorageOnJSQueue(callID: callID, message: error.localizedDescription)
                            return
                        }
                        guard let responseData,
                              let decoded = try? JSONDecoder().decode(PluginStorageResponse.self, from: responseData)
                        else {
                            rejectStorageOnJSQueue(callID: callID, message: "Invalid storage response from host.")
                            return
                        }
                        resolveStorageOnJSQueue(callID: callID, response: decoded)
                    }
            }
        jsContext.setObject(nativeStorage, forKeyedSubscript: "__nativeStorage" as NSString)

        let nativeCapability: @convention(block) (String, String, String)
            -> () = { [weak self] callID, kindRaw, payloadJSON in
                guard let self else { return }
                guard let hostProxy else {
                    rejectCapabilityOnJSQueue(callID: callID, message: "Host proxy unavailable.")
                    return
                }
                guard let kind = PluginCapabilityKind(rawValue: kindRaw) else {
                    rejectCapabilityOnJSQueue(callID: callID, message: "Unknown host capability '\(kindRaw)'.")
                    return
                }
                let capabilityReq = PluginCapabilityRequest(
                    requestID: parentRequestID,
                    pluginID: pluginID,
                    kind: kind,
                    payloadJSON: payloadJSON
                )
                guard let payloadData = try? JSONEncoder().encode(capabilityReq) else {
                    rejectCapabilityOnJSQueue(callID: callID, message: "Failed to encode capability request.")
                    return
                }
                hostProxy
                    .performHostCapability(parentRequestID, payload: payloadData) { [weak self] responseData, error in
                        guard let self else { return }
                        if let error {
                            rejectCapabilityOnJSQueue(callID: callID, message: error.localizedDescription)
                            return
                        }
                        guard let responseData,
                              let decoded = try? JSONDecoder().decode(PluginCapabilityResponse.self, from: responseData)
                        else {
                            rejectCapabilityOnJSQueue(callID: callID, message: "Invalid capability response from host.")
                            return
                        }
                        resolveCapabilityOnJSQueue(callID: callID, payloadJSON: decoded.payloadJSON)
                    }
            }
        jsContext.setObject(nativeCapability, forKeyedSubscript: "__nativeHostCapability" as NSString)
    }

    private func resolveHTTPStreamOnJSQueue(localID: String, metadata: PluginHTTPStreamMetadata) {
        callJSOnQueue("__resolveHTTPStream", arguments: [
            localID,
            [
                "status": metadata.status,
                "statusText": metadata.statusText,
                "url": metadata.url,
                "headers": metadata.headers,
            ],
        ])
    }

    private func rejectHTTPStreamOnJSQueue(localID: String, message: String) {
        callJSOnQueue("__rejectHTTPStream", arguments: [localID, message])
    }

    private func resolveStorageOnJSQueue(callID: String, response: PluginStorageResponse) {
        var payload: [String: Any] = [:]
        if let jsonValue = response.jsonValue { payload["jsonValue"] = jsonValue }
        if let keys = response.keys { payload["keys"] = keys }
        callJSOnQueue("__resolveStorage", arguments: [callID, payload])
    }

    private func rejectStorageOnJSQueue(callID: String, message: String) {
        callJSOnQueue("__rejectStorage", arguments: [callID, message])
    }

    private func resolveCapabilityOnJSQueue(callID: String, payloadJSON: String) {
        callJSOnQueue("__resolveCapability", arguments: [callID, payloadJSON])
    }

    private func rejectCapabilityOnJSQueue(callID: String, message: String) {
        callJSOnQueue("__rejectCapability", arguments: [callID, message])
    }

    private func installSecretBridge(into jsContext: JSContext) {
        let parentRequestID = request.requestID
        let nativeReadSecret: @convention(block) (String, String) -> () = { [weak self] secretID, key in
            guard let self else { return }
            guard let hostProxy else {
                rejectSecretOnJSQueue(secretID: secretID, message: "Host proxy unavailable.")
                return
            }
            hostProxy.readSecret(parentRequestID, key: key) { [weak self] value, error in
                guard let self else { return }
                if let error {
                    rejectSecretOnJSQueue(secretID: secretID, message: error.localizedDescription)
                    return
                }
                resolveSecretOnJSQueue(secretID: secretID, value: value)
            }
        }
        jsContext.setObject(nativeReadSecret, forKeyedSubscript: "__nativeReadSecret" as NSString)
    }

    private func configureHostNamespace(in jsContext: JSContext) {
        let env = request.env ?? PluginRuntimeEnv(pluginId: request.pluginID)
        let envJSON = (try? JSONEncoder().encode(env)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let optionsJSON = (try? JSONEncoder().encode(request.options ?? [:])).flatMap {
            String(data: $0, encoding: .utf8)
        } ?? "{}"
        jsContext.evaluateScript("__configureEasydictHost(\(envJSON), \(optionsJSON));")
    }

    private func resolveSecretOnJSQueue(secretID: String, value: String?) {
        callJSOnQueue("__resolveSecret", arguments: [secretID, value ?? NSNull()])
    }

    private func rejectSecretOnJSQueue(secretID: String, message: String) {
        callJSOnQueue("__rejectSecret", arguments: [secretID, message])
    }

    private func resolveFetchOnJSQueue(fetchID: String, response: PluginHTTPResponse) {
        callJSOnQueue("__resolveFetch", arguments: [
            fetchID,
            [
                "status": response.status, "statusText": response.statusText,
                "url": response.url, "headers": response.headers, "bodyBase64": response.bodyBase64,
            ],
        ])
    }

    private func rejectFetchOnJSQueue(fetchID: String, message: String) {
        callJSOnQueue("__rejectFetch", arguments: [fetchID, message])
    }

    private func resolveCryptoOnJSQueue(cryptoID: String, digest: String) {
        callJSOnQueue("__resolveCrypto", arguments: [cryptoID, digest])
    }

    private func rejectCryptoOnJSQueue(cryptoID: String, message: String) {
        callJSOnQueue("__rejectCrypto", arguments: [cryptoID, message])
    }

    private func callJSOnQueue(_ functionName: String, arguments: [Any]) {
        executionQueue.async { [weak self] in
            guard let self, !self.stateLock.withLock({ self.isFinished || self.isCancelled }) else { return }
            context?.objectForKeyedSubscript(functionName)?.call(withArguments: arguments)
        }
    }
}
