//
//  UDSClient.swift
//  EasydictCLI
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - CLIExitCode

enum CLIExitCode: Int32 {
    case success = 0
    case generalError = 1
    case usageError = 2
    case appUnavailable = 3
    case interrupted = 130
}

// MARK: - UDSClientError

enum UDSClientError: LocalizedError {
    case appUnavailable(String)
    case transportError(String)
    case protocolError(String)
    case serverError(code: CLIErrorCode, message: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .appUnavailable(message),
             let .protocolError(message),
             let .serverError(_, message),
             let .transportError(message):
            message
        }
    }

    var exitCode: CLIExitCode {
        switch self {
        case .appUnavailable:
            return .appUnavailable
        case let .serverError(code, _):
            switch code {
            case .invalidInput, .invalidRequest, .unsupportedService:
                return .usageError
            case .cancelled:
                return .interrupted
            case .appUnavailable:
                return .appUnavailable
            case .internalError, .serviceError:
                return .generalError
            }
        case .protocolError, .transportError:
            return .generalError
        }
    }
}

// MARK: - AppTargetResolution

struct AppTargetResolution {
    // MARK: Internal

    let appBundleURL: URL?
    let bundleIdentifier: String
    let socketPath: String
    let appVersion: String?
    let appBuild: String?

    var formattedVersion: String {
        if let appVersion, !appVersion.isEmpty {
            if let appBuild, !appBuild.isEmpty {
                return "\(appVersion) (\(appBuild))"
            }
            return appVersion
        }
        return "unknown"
    }

    /// Resolves the enclosing `.app` bundle (if running from `<App>.app/Contents/MacOS/easydict-cli`
    /// or a symlink pointing to it), its bundle identifier, version metadata, and Unix domain socket path.
    static func resolve(
        executablePath: String? = nil,
        bundleIDOverride: String? = nil,
        socketOverride: String? = nil
    )
        -> Self {
        let rawPath = executablePath ?? currentExecutablePath() ?? CommandLine.arguments.first ?? ""
        let resolvedURL = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
        let appBundleURL = findEnclosingAppBundle(from: resolvedURL)

        let infoPlist: NSDictionary? = appBundleURL.flatMap { url in
            let infoPlistURL = url.appendingPathComponent("Contents/Info.plist")
            return NSDictionary(contentsOf: infoPlistURL)
        }
        let detectedBundleID = infoPlist?["CFBundleIdentifier"] as? String
        let detectedVersion = infoPlist?["CFBundleShortVersionString"] as? String
        let detectedBuild = infoPlist?["CFBundleVersion"] as? String

        let bundleID = bundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? detectedBundleID
            ?? "com.izual.Easydict"

        let socketPath: String = if let socketOverride = socketOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
            socketOverride
        } else {
            CLISocketPath.socketPath(forBundleIdentifier: bundleID)
        }

        return Self(
            appBundleURL: detectedBundleID == bundleID ? appBundleURL : nil,
            bundleIdentifier: bundleID,
            socketPath: socketPath,
            appVersion: detectedVersion,
            appBuild: detectedBuild
        )
    }

    // MARK: Private

    /// Queries the kernel for the actual executable path via `_NSGetExecutablePath`,
    /// which works reliably even when invoked via `$PATH` (where `argv[0]` has no slashes).
    private static func currentExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func findEnclosingAppBundle(from executableURL: URL) -> URL? {
        var current = executableURL.deletingLastPathComponent()
        for _ in 0 ..< 4 {
            if current.pathExtension == "app" {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }
}

// MARK: - ActiveSocketGuard

private final class ActiveSocketGuard: @unchecked Sendable {
    // MARK: Internal

    static let shared = ActiveSocketGuard()

    func set(fd: Int32) {
        lock.lock()
        activeFD = fd
        lock.unlock()
    }

    func clear(fd: Int32) {
        lock.lock()
        if activeFD == fd {
            activeFD = -1
        }
        lock.unlock()
    }

    func interrupt() {
        lock.lock()
        let fd = activeFD
        activeFD = -1
        lock.unlock()
        if fd >= 0 {
            let cancelFrame = "{\"version\":\(CLIProtocol.version),\"cmd\":\"cancel\"}\n"
            cancelFrame.withCString { ptr in
                _ = Darwin.send(fd, ptr, strlen(ptr), MSG_DONTWAIT)
            }
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var activeFD: Int32 = -1
}

// MARK: - UDSClient

final class UDSClient {
    // MARK: Lifecycle

    init(
        target: AppTargetResolution,
        autoLaunch: Bool = true,
        launchTimeoutSeconds: TimeInterval = 6.0
    ) {
        self.target = target
        self.autoLaunch = autoLaunch
        self.launchTimeoutSeconds = launchTimeoutSeconds
    }

    // MARK: Internal

    let target: AppTargetResolution
    let autoLaunch: Bool
    let launchTimeoutSeconds: TimeInterval

    func send(
        _ request: CLIRequest,
        onChunk: (String) throws -> () = { _ in }
    ) throws
        -> CLIResponseFrame {
        let fd = try connectOrLaunch()
        ActiveSocketGuard.shared.set(fd: fd)
        defer {
            ActiveSocketGuard.shared.clear(fd: fd)
            Darwin.close(fd)
        }

        installSignalHandlersOnce()

        var noSigPipe: Int32 = 1
        setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var payload = try JSONEncoder().encode(request)
        payload.append(UInt8(ascii: "\n"))
        try writeAll(fd: fd, data: payload)

        return try readResponses(fd: fd, onChunk: onChunk)
    }

    // MARK: Private

    private static var signalHandlersInstalled = false
    private static let signalQueue = DispatchQueue(label: "com.izual.Easydict.cli.signals")
    private static var signalSources: [DispatchSourceSignal] = []

    private func installSignalHandlersOnce() {
        Self.signalQueue.sync {
            guard !Self.signalHandlersInstalled else { return }
            Self.signalHandlersInstalled = true

            signal(SIGPIPE, SIG_IGN)
            for sig in [SIGINT, SIGTERM] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: Self.signalQueue)
                source.setEventHandler {
                    ActiveSocketGuard.shared.interrupt()
                    Darwin._exit(CLIExitCode.interrupted.rawValue)
                }
                source.resume()
                Self.signalSources.append(source)
            }
        }
    }

    private func connectOrLaunch() throws -> Int32 {
        if let fd = tryConnect(path: target.socketPath) {
            return fd
        }

        guard autoLaunch else {
            throw UDSClientError.appUnavailable(
                "Easydict is not running (socket not found at \(target.socketPath)). Launch Easydict or omit --no-launch."
            )
        }

        try launchAppInBackground()

        let deadline = Date().addingTimeInterval(launchTimeoutSeconds)
        while Date() < deadline {
            usleep(100_000) // 100ms
            if let fd = tryConnect(path: target.socketPath) {
                return fd
            }
        }

        throw UDSClientError.appUnavailable(
            "Timed out waiting for Easydict (\(target.bundleIdentifier)) to become ready at \(target.socketPath)."
        )
    }

    private func tryConnect(path: String) -> Int32? {
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < CLISocketPath.maxUnixSocketPathBytes else {
            return nil
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            pathBytes.withUnsafeBufferPointer { buf in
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
        if result == 0 {
            return fd
        }

        Darwin.close(fd)
        return nil
    }

    private func launchAppInBackground() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let appBundleURL = target.appBundleURL {
            process.arguments = ["-g", "-j", appBundleURL.path]
        } else {
            process.arguments = ["-g", "-j", "-b", target.bundleIdentifier]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw UDSClientError.appUnavailable("Failed to launch Easydict: \(error.localizedDescription)")
        }

        guard process.terminationStatus == 0 else {
            throw UDSClientError.appUnavailable(
                "Could not launch Easydict (\(target.bundleIdentifier)). Is Easydict installed?"
            )
        }
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            let total = rawBuffer.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    throw UDSClientError.transportError("Failed to write CLI request (errno=\(errno))")
                }
            }
        }
    }

    private func readResponses(
        fd: Int32,
        onChunk: (String) throws -> ()
    ) throws
        -> CLIResponseFrame {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let decoder = JSONDecoder()

        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(contentsOf: chunk[0 ..< count])
                while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let lineData = buffer.subdata(in: buffer.startIndex ..< newlineIndex)
                    buffer.removeSubrange(buffer.startIndex ... newlineIndex)
                    guard !lineData.isEmpty else { continue }

                    let frame: CLIResponseFrame
                    do {
                        frame = try decoder.decode(CLIResponseFrame.self, from: lineData)
                    } catch {
                        throw UDSClientError.protocolError(
                            "Malformed response from Easydict: \(error.localizedDescription)"
                        )
                    }

                    switch frame.type {
                    case .chunk:
                        if let content = frame.content {
                            try onChunk(content)
                        }
                    case .result:
                        return frame
                    case .error:
                        let code = frame.error?.code ?? .internalError
                        let message = frame.error?.message ?? "Unknown error"
                        throw UDSClientError.serverError(code: code, message: message)
                    }
                }
            } else if count == 0 {
                throw UDSClientError.transportError("Connection closed before receiving final response")
            } else if errno == EINTR {
                continue
            } else {
                throw UDSClientError.transportError("Failed to read CLI response (errno=\(errno))")
            }
        }
    }
}

extension String {
    fileprivate var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
