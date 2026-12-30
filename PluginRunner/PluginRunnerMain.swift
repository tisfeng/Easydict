//
//  PluginRunnerMain.swift
//  PluginRunner
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginRunnerService

final class PluginRunnerService: NSObject, PluginRunnerXPCProtocol, @unchecked Sendable {
    // MARK: Lifecycle

    init(connection: NSXPCConnection) {
        self.connection = connection
        super.init()
    }

    // MARK: Internal

    func execute(_ requestData: Data, withReply reply: @escaping (Data?, NSError?) -> ()) {
        let request: PluginExecutionRequest
        do {
            request = try JSONDecoder().decode(PluginExecutionRequest.self, from: requestData)
        } catch {
            let pluginError = PluginError(code: .invalidRequest, message: "Invalid execution request: \(error)")
            reply(nil, pluginError.asNSError)
            return
        }

        let hostProxy = connection?.remoteObjectProxyWithErrorHandler { _ in
            // Individual XPC callback failures are handled via per-request completion timeouts or disconnects.
        } as? PluginHostXPCProtocol

        let session = PluginJSExecutionSession(
            request: request,
            hostProxy: hostProxy
        )

        sessionsLock.withLock {
            activeSessions[request.requestID] = session
        }

        session.start { [weak self] result in
            self?.sessionsLock.withLock {
                _ = self?.activeSessions.removeValue(forKey: request.requestID)
            }
            switch result {
            case let .success(translateResult):
                do {
                    let encoded = try JSONEncoder().encode(translateResult)
                    reply(encoded, nil)
                } catch {
                    let encodeError = PluginError(code: .invalidResult, message: "Failed to encode result: \(error)")
                    reply(nil, encodeError.asNSError)
                }
            case let .failure(error):
                reply(nil, error.asNSError)
            }
        }
    }

    func cancelRequest(_ requestID: String) {
        let session = sessionsLock.withLock { activeSessions.removeValue(forKey: requestID) }
        session?.cancel()
    }

    func ping(withReply reply: @escaping (Int32) -> ()) {
        reply(getpid())
    }

    func deliverHTTPStreamChunk(_ streamID: String, chunkBase64: String) {
        let parentID = streamID.components(separatedBy: "::").first ?? streamID
        let session = sessionsLock.withLock { activeSessions[parentID] }
        session?.deliverHTTPStreamChunk(streamID: streamID, chunkBase64: chunkBase64)
    }

    func finishHTTPStream(_ streamID: String, error: NSError?) {
        let parentID = streamID.components(separatedBy: "::").first ?? streamID
        let session = sessionsLock.withLock { activeSessions[parentID] }
        session?.finishHTTPStream(streamID: streamID, error: error)
    }

    // MARK: Private

    private weak var connection: NSXPCConnection?
    private let sessionsLock = NSLock()
    private var activeSessions: [String: PluginJSExecutionSession] = [:]
}

// MARK: - PluginRunnerDelegate

final class PluginRunnerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: PluginRunnerXPCProtocol.self)
        newConnection.remoteObjectInterface = NSXPCInterface(with: PluginHostXPCProtocol.self)
        newConnection.exportedObject = PluginRunnerService(connection: newConnection)
        newConnection.resume()
        return true
    }
}

// MARK: - PluginRunnerMain

@main
enum PluginRunnerMain {
    static func main() {
        let delegate = PluginRunnerDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
    }
}
