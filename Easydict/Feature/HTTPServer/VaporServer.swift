//
//  vapor.swift
//  Easydict
//
//  Created by tisfeng on 2024/7/15.
//  Copyright © 2024 izual. All rights reserved.
//

import AppKit
import Combine
import Defaults
import Logging
import NIOCore
import NIOPosix
import os
import Vapor

// MARK: - HTTPServer

@MainActor
final class VaporServer: ObservableObject {
    // MARK: Lifecycle

    init() {
        do {
            // Vapor template code https://github.com/vapor/template-bare/blob/main/Sources/App/entrypoint.swift

            self.env = try Environment.detect()
            guard var env else {
                return
            }

            // These code should be run only once.
            try LoggingSystem.bootstrap(from: &env)

            // This attempts to install NIO as the Swift Concurrency global executor.
            // You should not call any async functions before this point.
            let executorTakeoverSuccess = NIOSingletons
                .unsafeTryInstallSingletonPosixEventLoopGroupAsConcurrencyGlobalExecutor()
            logInfo(
                "Running with \(executorTakeoverSuccess ? "SwiftNIO" : "standard") Swift Concurrency default executor"
            )
        } catch {
            logError("Failed to detect environment: \(error)")
        }
    }

    // MARK: Internal

    struct Listener: Equatable {
        let host: String
        let port: Int
        let requestedPort: String

        var address: String { "http://\(host):\(port)" }
    }

    static let shared = VaporServer()

    nonisolated static var activeListeningPort: Int? {
        activePortLock.withLock { $0 }
    }

    @Published private(set) var listener: Listener? {
        didSet {
            let currentPort = listener?.port
            Self.activePortLock.withLock { $0 = currentPort }
        }
    }

    var httpPort: Int {
        listener?.port ?? Int(Defaults[.httpPort]) ?? 8080
    }

    /// Serialize shutdown and startup even if the switch changes while Vapor is binding.
    func startServer(isOn: Bool) async {
        wantsServer = isOn
        guard !updating else { return }
        updating = true
        defer { updating = false }

        while wantsServer != (app != nil) {
            if let running = app {
                listener = nil
                try? await running.asyncShutdown()
                app = nil
            } else {
                let port = Defaults[.httpPort]
                do {
                    try await start(port: port)
                } catch {
                    guard wantsServer else { return }
                    Defaults[.enableHTTPServer] = false
                    logError("Failed to start server: \(error)")
                    showAlert(error: error, port: port)
                    return
                }
            }
        }
    }

    // MARK: Private

    private nonisolated static let activePortLock = OSAllocatedUnfairLock<Int?>(initialState: nil)

    private var env: Environment?
    private var app: Application?
    private var wantsServer = false
    private var updating = false

    private func effectivePort(_ port: String) -> String {
        port.isEmpty ? "8080" : port
    }

    private func start(port: String) async throws {
        guard let env, let number = UInt16(effectivePort(port)) else { throw URLError(.badURL) }
        let server = try await Application.make(env)
        server.http.server.configuration.hostname = "127.0.0.1"
        server.http.server.configuration.port = Int(number)

        do {
            try routes(server, access: .shared)
            // execute() also waits for shutdown. Publish only after the socket has bound.
            try await server.startup()
            guard let socket = server.http.server.shared.localAddress,
                  let host = socket.ipAddress, let boundPort = socket.port else {
                throw URLError(.cannotConnectToHost)
            }
            app = server
            if wantsServer {
                listener = Listener(host: host, port: boundPort, requestedPort: port)
            }
        } catch {
            try? await server.asyncShutdown()
            throw error
        }
    }

    private func showAlert(error: Error, port: String) {
        let alert = NSAlert()
        if let ioError = error as? NIOCore.IOError, ioError.errnoCode == EADDRINUSE {
            alert.messageText = I18nHelper.localizedString("error.start_server.title")
            alert.informativeText = I18nHelper.localizedString("error.start_server.port_in_use \(effectivePort(port))")
        } else {
            alert.messageText = I18nHelper.localizedString("error.start_server \(port)")
            alert.informativeText = String(describing: error)
        }
        alert.addButton(withTitle: I18nHelper.localizedString("common.ok"))
        alert.runModal()
    }
}
