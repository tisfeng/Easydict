//
//  CLIServerTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
@testable import Easydict
import Foundation
import Testing

// MARK: - CLIServerTests

@Suite("Native CLI Server & Protocol")
struct CLIServerTests {
    // MARK: Internal

    @Test("Socket path stays within macOS sun_path limit and isolates bundles")
    func socketPathIsolationAndLengthLimit() {
        let releasePath = CLISocketPath.socketPath(
            forBundleIdentifier: "com.izual.Easydict",
            environment: [:]
        )
        let debugPath = CLISocketPath.socketPath(
            forBundleIdentifier: "com.izual.Easydict-debug",
            environment: [:]
        )

        #expect(releasePath != debugPath)
        #expect(releasePath.utf8.count < CLISocketPath.maxUnixSocketPathBytes)
        #expect(debugPath.utf8.count < CLISocketPath.maxUnixSocketPathBytes)

        let overridden = CLISocketPath.socketPath(
            forBundleIdentifier: "com.izual.Easydict",
            environment: [CLISocketPath.environmentOverrideKey: "/tmp/custom-easydict.sock"]
        )
        #expect(overridden == "/tmp/custom-easydict.sock")
    }

    @Test("CLI protocol NDJSON round-trips structured translate results")
    func protocolRoundTrip() throws {
        let result = CLITranslateResult(
            translatedText: "你好",
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            serviceType: "google",
            htmlStrings: nil,
            dictionaryEntry: .object([
                "word": .string("hello"),
                "phonetics": .array([.string("/həˈləʊ/")]),
            ])
        )
        let frame = CLIResponseFrame(type: .result, translate: result)
        let encoded = try JSONEncoder().encode(frame)
        let decoded = try JSONDecoder().decode(CLIResponseFrame.self, from: encoded)

        #expect(decoded.type == .result)
        #expect(decoded.translate?.translatedText == "你好")
        #expect(decoded.translate?.sourceLanguage == "en")
        #expect(decoded.translate?.targetLanguage == "zh-Hans")
        #expect(decoded.translate?.dictionaryEntry == result.dictionaryEntry)
    }

    @Test("CLIServer serves status, services, and rejects invalid protocol versions over UDS")
    func serverEndToEndOverUDS() throws {
        let socketPath = "/tmp/ed-test-\(UUID().uuidString.prefix(8)).sock"
        let server = CLIServer(socketPath: socketPath)
        defer {
            server.stop()
            unlink(socketPath)
        }

        #expect(server.start())
        #expect(server.isRunning)

        // Verify socket file permissions are restricted to current user (0600).
        var statBuf = stat()
        #expect(stat(socketPath, &statBuf) == 0)
        #expect((statBuf.st_mode & 0o777) == 0o600)

        // 1. Status request
        let statusResponse = try sendRequest(CLIRequest(cmd: .status), to: socketPath)
        #expect(statusResponse.type == .result)
        #expect(statusResponse.status?.socketPath == socketPath)

        // 2. Services list request
        let servicesResponse = try sendRequest(
            CLIRequest(cmd: .services, services: CLIServicesPayload(enabledOnly: false)),
            to: socketPath
        )
        #expect(servicesResponse.type == .result)
        #expect(!(servicesResponse.services ?? []).isEmpty)

        // 3. Unsupported protocol version returns structured error frame
        let badVersionResponse = try sendRequest(
            CLIRequest(version: 999, cmd: .status),
            to: socketPath
        )
        #expect(badVersionResponse.type == .error)
        #expect(badVersionResponse.error?.code == .invalidRequest)

        server.stop()
        #expect(!server.isRunning)
        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test("Server preserves files and symlinks at startup and replacement files at shutdown")
    func preserveNonSockets() throws {
        let path = "/tmp/ed-file-\(UUID().uuidString).sock"
        let server = CLIServer(socketPath: path)
        defer {
            server.stop()
            unlink(path)
        }
        let data = Data("keep".utf8)
        let url = URL(fileURLWithPath: path)
        try data.write(to: url)
        #expect(!server.start())
        #expect(try Data(contentsOf: url) == data)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".missing")
        #expect(!server.start())
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == path + ".missing")
        try FileManager.default.removeItem(at: url)
        try #require(server.start())
        try data.write(to: url, options: .atomic)
        server.stop()
        #expect(try Data(contentsOf: url) == data)
    }

    @Test("A stale socket can be reclaimed, but a live listener cannot be displaced")
    func staleSocketCleanup() throws {
        let path = "/tmp/ed-stale-\(UUID().uuidString).sock"
        defer { unlink(path) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        var address = socketAddress(path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(fd)
        try #require(result == 0)
        let server = CLIServer(socketPath: path)
        defer { server.stop() }
        try #require(server.start())
        #expect(!CLIServer(socketPath: path).start())
        #expect(try sendRequest(CLIRequest(cmd: .status), to: path).type == .result)
    }

    @Test("A cancellation coalesced with the request prevents dispatch")
    func coalescedCancellation() throws {
        let path = "/tmp/ed-cancel-\(UUID().uuidString).sock"
        let server = CLIServer(socketPath: path)
        defer { server.stop() }
        try #require(server.start())
        let response = try sendRequest(CLIRequest(cmd: .status), to: path, cancelImmediately: true)
        #expect(response.error?.code == .cancelled)
    }

    @Test("Service type resolution accepts case-insensitive CLI names and preserves instance UUID")
    func caseInsensitiveServiceResolution() {
        let api = LocalAPIService.shared
        #expect(api.resolveServiceTypeID("google") == ServiceType.google.rawValue)
        #expect(api.resolveServiceTypeID("deepl") == ServiceType.deepL.rawValue)
        #expect(api.resolveServiceTypeID("Google") == ServiceType.google.rawValue)
        #expect(
            api.resolveServiceTypeID("customopenai#ABC-123")
                == "\(ServiceType.customOpenAI.rawValue)#ABC-123"
        )
    }

    @Test("CLIServer still returns response when client half-closes write side with SHUT_WR")
    func halfCloseWriteSideDoesNotCancelRequest() throws {
        let socketPath = "/tmp/ed-halfclose-\(UUID().uuidString.prefix(8)).sock"
        let server = CLIServer(socketPath: socketPath)
        defer {
            server.stop()
            unlink(socketPath)
        }

        #expect(server.start())
        let response = try sendRequest(CLIRequest(cmd: .status), to: socketPath, halfCloseAfterWrite: true)
        #expect(response.type == .result)
        #expect(response.status?.socketPath == socketPath)
    }

    // MARK: Private

    private func socketAddress(_ socketPath: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                memcpy(ptr, base, buf.count)
                ptr.advanced(by: buf.count).pointee = 0
            }
        }

        return addr
    }

    private func sendRequest(
        _ request: CLIRequest,
        to socketPath: String,
        halfCloseAfterWrite: Bool = false,
        cancelImmediately: Bool = false
    ) throws
        -> CLIResponseFrame {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = socketAddress(socketPath)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connectResult == 0)

        var data = try JSONEncoder().encode(request)
        data.append(UInt8(ascii: "\n"))
        if cancelImmediately {
            data.append(try JSONEncoder().encode(CLIRequest(cmd: .cancel)))
            data.append(UInt8(ascii: "\n"))
        }
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            _ = write(fd, base, rawBuffer.count)
        }
        if halfCloseAfterWrite {
            shutdown(fd, SHUT_WR)
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                if let nl = chunk[0 ..< count].firstIndex(of: UInt8(ascii: "\n")) {
                    responseData.append(contentsOf: chunk[0 ..< nl])
                    break
                }
                responseData.append(contentsOf: chunk[0 ..< count])
            } else {
                break
            }
        }

        return try JSONDecoder().decode(CLIResponseFrame.self, from: responseData)
    }
}
