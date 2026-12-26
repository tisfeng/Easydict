//
//  CLIServer.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - CLIServer

/// Local Unix domain socket server speaking NDJSON for the native `easydict` CLI.
/// Listens on a per-user `0600` socket, validates peer UID with `getpeereid`, and cancels
/// in-flight Swift tasks when a CLI client disconnects (for example on Ctrl+C).
final class CLIServer: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        socketPath: String? = nil,
        apiService: LocalAPIService = .shared
    ) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.izual.Easydict"
        self.socketPath = socketPath ?? CLISocketPath.socketPath(forBundleIdentifier: bundleID)
        self.apiService = apiService
    }

    deinit {
        stop()
    }

    // MARK: Internal

    static let shared = CLIServer()

    let socketPath: String

    var isRunning: Bool {
        stateQueue.sync { listenFD >= 0 }
    }

    /// Starts listening on the Unix domain socket. Safe to call multiple times.
    @discardableResult
    func start() -> Bool {
        stateQueue.sync {
            guard listenFD < 0 else { return true }
            return startLocked()
        }
    }

    /// Stops accepting new connections, cancels active tasks, and removes the socket file.
    func stop() {
        stateQueue.sync {
            stopLocked()
        }
    }

    // MARK: Private

    private let apiService: LocalAPIService
    private let stateQueue = DispatchQueue(label: "com.izual.Easydict.cli-server.state")
    private let ioQueue = DispatchQueue(
        label: "com.izual.Easydict.cli-server.io",
        attributes: .concurrent
    )

    private var boundSocket: stat?
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var activeConnections: [UUID: ActiveConnection] = [:]

    private func startLocked() -> Bool {
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < CLISocketPath.maxUnixSocketPathBytes else {
            logError("CLI socket path exceeds macOS sun_path limit (\(pathBytes.count) bytes): \(socketPath)")
            return false
        }

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            logError("Failed to prepare CLI socket directory \(parentDir): \(error)")
            return false
        }

        var existing = stat()
        if lstat(socketPath, &existing) == 0 {
            guard isOwnedSocket(existing), isStaleSocket(at: socketPath),
                  removeSocket(matching: existing) else { return false }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logError("Failed to create CLI Unix socket: errno=\(errno)")
            return false
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            pathBytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                memcpy(ptr, base, buf.count)
                ptr.advanced(by: buf.count).pointee = 0
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            logError("Failed to bind CLI socket at \(socketPath): errno=\(err)")
            return false
        }

        var bound = stat()
        guard lstat(socketPath, &bound) == 0, isOwnedSocket(bound) else {
            close(fd)
            return false
        }

        guard chmod(socketPath, 0o600) == 0, listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            removeSocket(matching: bound)
            logError("Failed to listen on CLI socket \(socketPath): errno=\(err)")
            return false
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: stateQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnectionsLocked()
        }
        source.setCancelHandler {
            close(fd)
        }

        boundSocket = bound
        listenFD = fd
        acceptSource = source
        source.resume()
        logInfo("CLI server listening at \(socketPath)")
        return true
    }

    private func stopLocked() {
        guard listenFD >= 0 else { return }

        let connections = activeConnections.values
        activeConnections.removeAll()
        for connection in connections {
            connection.cancel()
        }

        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        if let boundSocket { removeSocket(matching: boundSocket) }
        boundSocket = nil
        logInfo("CLI server stopped")
    }

    private func acceptPendingConnectionsLocked() {
        while listenFD >= 0 {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    break
                }
                logError("CLI server accept error: errno=\(errno)")
                break
            }

            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            // Accepted sockets inherit O_NONBLOCK on macOS/BSD; restore blocking mode
            // so SO_RCVTIMEO governs initial request reads reliably.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )

            // Verify peer UID matches current user.
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
                logError("Rejected CLI connection from unauthorized peer uid=\(peerUID)")
                close(clientFD)
                continue
            }

            let connectionID = UUID()
            let connection = ActiveConnection(fd: clientFD)
            activeConnections[connectionID] = connection

            ioQueue.async { [weak self] in
                self?.serveConnection(connection, id: connectionID)
            }
        }
    }

    private func removeConnection(id: UUID) {
        stateQueue.async { [weak self] in
            self?.activeConnections.removeValue(forKey: id)
        }
    }

    private func serveConnection(_ connection: ActiveConnection, id: UUID) {
        // Set a bounded read timeout for receiving the initial request line.
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(
            connection.fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        setsockopt(connection.fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let requestLine: Data
        do {
            requestLine = try readLine(fd: connection.fd, maxBytes: CLIProtocol.maxRequestLineBytes)
        } catch is CancellationError {
            _ = connection.sendFrame(.error(code: .cancelled, message: "Request cancelled"))
            connection.close()
            removeConnection(id: id)
            return
        } catch {
            _ = connection.sendFrame(.error(code: .invalidRequest, message: error.localizedDescription))
            connection.close()
            removeConnection(id: id)
            return
        }

        let request: CLIRequest
        do {
            request = try JSONDecoder().decode(CLIRequest.self, from: requestLine)
        } catch {
            _ = connection.sendFrame(
                .error(code: .invalidRequest, message: "Malformed CLI request: \(error.localizedDescription)")
            )
            connection.close()
            removeConnection(id: id)
            return
        }

        guard request.version == CLIProtocol.version else {
            _ = connection.sendFrame(
                .error(
                    code: .invalidRequest,
                    message: "Unsupported protocol version \(request.version); expected \(CLIProtocol.version)"
                )
            )
            connection.close()
            removeConnection(id: id)
            return
        }

        guard !connection.peerDisconnected else {
            connection.close()
            removeConnection(id: id)
            return
        }

        let task = Task { [weak self] in
            defer {
                connection.close()
                self?.removeConnection(id: id)
            }
            guard let self, !Task.isCancelled else { return }
            await handleRequest(request, on: connection)
        }

        connection.attach(task: task, monitorQueue: ioQueue)
    }

    private func handleRequest(_ request: CLIRequest, on connection: ActiveConnection) async {
        do {
            switch request.cmd {
            case .translate:
                guard let payload = request.translate else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing translate payload")
                }
                let isBatch = payload.allEnabledServices == true || (payload.serviceTypes?.count ?? 0) > 1
                if isBatch {
                    let items = try await apiService.translateBatchForCLI(payload: payload)
                    _ = connection.sendFrame(CLIResponseFrame(type: .result, translateBatch: items))
                } else {
                    let result = try await apiService.translateForCLI(payload: payload) { chunk in
                        try Task.checkCancellation()
                        if !connection.sendFrame(.chunk(chunk)) {
                            throw CancellationError()
                        }
                    }
                    _ = connection.sendFrame(CLIResponseFrame(type: .result, translate: result))
                }

            case .explain, .polish, .summary:
                try await handleAIToolRequest(request, on: connection)

            case .ocr:
                guard let payload = request.ocr else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing ocr payload")
                }
                let result = try await apiService.ocr(payload: payload)
                _ = connection.sendFrame(CLIResponseFrame(type: .result, ocr: result))

            case .detect:
                guard let payload = request.detect else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing detect payload")
                }
                let result = try await apiService.detect(text: payload.text)
                _ = connection.sendFrame(CLIResponseFrame(type: .result, detect: result))

            case .selectedText:
                let result = try await apiService.selectedText()
                _ = connection.sendFrame(CLIResponseFrame(type: .result, selectedText: result))

            case .speak:
                guard let payload = request.speak else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing speak payload")
                }
                let result = try await apiService.speak(payload: payload)
                _ = connection.sendFrame(CLIResponseFrame(type: .result, action: result))

            case .query:
                let payload = request.query ?? CLIQueryPayload()
                let result = try await MainActor.run {
                    try apiService.triggerQuery(payload: payload)
                }
                _ = connection.sendFrame(CLIResponseFrame(type: .result, action: result))

            case .action:
                guard let payload = request.action else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing action payload")
                }
                let result = try await MainActor.run {
                    try apiService.triggerAction(name: payload.name)
                }
                _ = connection.sendFrame(CLIResponseFrame(type: .result, action: result))

            case .services:
                let enabledOnly = request.services?.enabledOnly ?? false
                let services = apiService.listServices(
                    enabledOnly: enabledOnly,
                    window: request.services?.window,
                    ocrOnly: request.services?.ocrOnly ?? false,
                    ttsOnly: request.services?.ttsOnly ?? false
                )
                _ = connection.sendFrame(CLIResponseFrame(type: .result, services: services))

            case .languages:
                let languages = apiService.listLanguages()
                _ = connection.sendFrame(CLIResponseFrame(type: .result, languages: languages))

            case .records:
                guard let payload = request.records else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing records payload")
                }
                let result = try await MainActor.run {
                    try apiService.handleRecords(payload: payload)
                }
                _ = connection.sendFrame(CLIResponseFrame(type: .result, records: result))

            case .anki:
                guard let payload = request.anki else {
                    throw LocalAPIError(code: .invalidRequest, message: "Missing anki payload")
                }
                let result = try await apiService.addToAnki(payload: payload)
                _ = connection.sendFrame(CLIResponseFrame(type: .result, anki: result))

            case .status:
                let status = await MainActor.run {
                    apiService.status(socketPath: socketPath)
                }
                _ = connection.sendFrame(CLIResponseFrame(type: .result, status: status))

            case .cancel:
                _ = connection.sendFrame(.error(code: .cancelled, message: "Request cancelled"))
            }
        } catch is CancellationError {
            _ = connection.sendFrame(.error(code: .cancelled, message: "Request cancelled"))
        } catch let error as LocalAPIError {
            _ = connection.sendFrame(.error(code: error.code, message: error.message))
        } catch let error as QueryError {
            let code: CLIErrorCode = error.type == .unsupportedServiceType ? .unsupportedService : .serviceError
            _ = connection.sendFrame(.error(code: code, message: error.localizedDescription))
        } catch {
            let queryError = QueryError.queryError(from: error)
            let message = queryError?.localizedDescription ?? error.localizedDescription
            _ = connection.sendFrame(.error(code: .serviceError, message: message))
        }
    }

    private func handleAIToolRequest(_ request: CLIRequest, on connection: ActiveConnection) async throws {
        guard let payload = request.polish else {
            throw LocalAPIError(code: .invalidRequest, message: "Missing \(request.cmd.rawValue) payload")
        }
        let sendChunk: @Sendable (String) async throws -> () = { chunk in
            try Task.checkCancellation()
            if !connection.sendFrame(.chunk(chunk)) {
                throw CancellationError()
            }
        }
        let result: CLIPolishResult = switch request.cmd {
        case .summary:
            try await apiService.summaryForCLI(payload: payload, onChunk: sendChunk)
        case .explain:
            try await apiService.explainForCLI(payload: payload, onChunk: sendChunk)
        default:
            try await apiService.polishForCLI(payload: payload, onChunk: sendChunk)
        }
        _ = connection.sendFrame(CLIResponseFrame(type: .result, polish: result))
    }

    private func isOwnedSocket(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid()
    }

    @discardableResult
    private func removeSocket(matching original: stat) -> Bool {
        var current = stat()
        guard lstat(socketPath, &current) == 0, isOwnedSocket(current),
              current.st_dev == original.st_dev, current.st_ino == original.st_ino else { return false }
        return unlink(socketPath) == 0
    }

    private func isStaleSocket(at path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < CLISocketPath.maxUnixSocketPathBytes else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                memcpy(ptr, base, buf.count)
                ptr.advanced(by: buf.count).pointee = 0
            }
        }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result < 0 && errno == ECONNREFUSED
    }

    private func readLine(fd: Int32, maxBytes: Int) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                if let newlineIndex = chunk[0 ..< count].firstIndex(of: UInt8(ascii: "\n")) {
                    guard buffer.count + newlineIndex <= maxBytes else {
                        throw LocalAPIError(code: .invalidRequest, message: "Request exceeds maximum size")
                    }
                    // One request per connection. Any following bytes signal cancellation,
                    // just as they do in the disconnect monitor.
                    guard newlineIndex + 1 == count else { throw CancellationError() }
                    buffer.append(contentsOf: chunk[0 ..< newlineIndex])
                    return buffer
                }
                buffer.append(contentsOf: chunk[0 ..< count])
                if buffer.count > maxBytes {
                    throw LocalAPIError(code: .invalidRequest, message: "Request exceeds maximum size")
                }
            } else if count == 0 {
                if buffer.isEmpty {
                    throw LocalAPIError(code: .invalidRequest, message: "Empty request")
                }
                return buffer
            } else if errno == EINTR {
                continue
            } else {
                throw LocalAPIError(code: .invalidRequest, message: "Failed to read request (errno=\(errno))")
            }
        }
    }
}

// MARK: - ActiveConnection

private final class ActiveConnection: @unchecked Sendable {
    // MARK: Lifecycle

    init(fd: Int32) {
        self.fd = fd
    }

    // MARK: Internal

    let fd: Int32

    /// Darwin reports POLLHUP for a write poll only once the peer stops reading too.
    var peerDisconnected: Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&descriptor, 1, 0) > 0 && descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
    }

    func attach(task: Task<(), Never>, monitorQueue: DispatchQueue) {
        lock.lock()
        guard !isClosed, !isCancelled else {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: monitorQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 256)
            let readCount = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if readCount == 0 {
                // Peer half-closed its write side (e.g. `shutdown(SHUT_WR)`). Keep serving the
                // response and stop monitoring reads to avoid a level-triggered EOF busy-loop.
                monitorHalfClose(on: monitorQueue)
            } else if readCount > 0 || (readCount < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                // Peer either sent an explicit cancel frame or reset the connection.
                cancel()
            }
        }
        // Own `close(fd)` in the cancel handler so `recv(fd, ...)` can never observe a reused fd.
        source.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        disconnectSource = source
        lock.unlock()
        source.resume()
    }

    @discardableResult
    func sendFrame(_ frame: CLIResponseFrame) -> Bool {
        guard var data = try? JSONEncoder().encode(frame) else { return false }
        data.append(UInt8(ascii: "\n"))

        // The sole writer closes the descriptor after the request. Cancellation
        // can therefore call shutdown while a slow peer blocks write.
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return false }
            var offset = 0
            let total = rawBuffer.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let currentTask = task
        if let source = disconnectSource, !isReadMonitorSuspended {
            isReadMonitorSuspended = true
            source.suspend()
        }
        // Interrupt a pending initial read or a blocked response write.
        if !isClosed {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        lock.unlock()

        currentTask?.cancel()
    }

    func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let source = disconnectSource
        disconnectSource = nil
        let wasSuspended = isReadMonitorSuspended
        isReadMonitorSuspended = false
        task = nil
        lock.unlock()

        if let source {
            if wasSuspended {
                source.resume()
            }
            source.cancel()
        } else {
            Darwin.close(fd)
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var isClosed = false
    private var isCancelled = false
    private var isReadMonitorSuspended = false
    private var task: Task<(), Never>?
    private var disconnectSource: DispatchSourceRead?

    private func monitorHalfClose(on queue: DispatchQueue) {
        lock.lock()
        guard !isClosed, !isCancelled, let source = disconnectSource else {
            lock.unlock()
            return
        }
        if !isReadMonitorSuspended {
            isReadMonitorSuspended = true
            source.suspend()
        }
        let disconnected = peerDisconnected
        lock.unlock()

        if disconnected {
            cancel()
        } else {
            // EOF stays readable after SHUT_WR. Only half-closed clients need a recheck.
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                self?.monitorHalfClose(on: queue)
            }
        }
    }
}
