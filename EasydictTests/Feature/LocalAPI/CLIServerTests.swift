//
//  CLIServerTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Defaults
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

        // 2. Services list request (including OCR/TTS capability flags)
        let servicesResponse = try sendRequest(
            CLIRequest(cmd: .services, services: CLIServicesPayload(enabledOnly: false)),
            to: socketPath
        )
        #expect(servicesResponse.type == .result)
        #expect(!(servicesResponse.services ?? []).isEmpty)

        let ttsServicesResponse = try sendRequest(
            CLIRequest(cmd: .services, services: CLIServicesPayload(enabledOnly: false, ttsOnly: true)),
            to: socketPath
        )
        #expect(ttsServicesResponse.type == .result)
        #expect(!(ttsServicesResponse.services ?? []).isEmpty)
        #expect((ttsServicesResponse.services ?? []).allSatisfy { $0.supportsTTS == true })
        #expect(ttsServicesResponse.services?.contains { $0.id == "mili-tts" && $0.enabled } == true)
        #expect(servicesResponse.services?.contains { $0.id == "mili-tts" } == false)

        // 2b. Languages list request
        let languagesResponse = try sendRequest(CLIRequest(cmd: .languages), to: socketPath)
        #expect(languagesResponse.type == .result)
        #expect((languagesResponse.languages ?? []).contains { $0.code == "zh-Hans" })
        #expect((languagesResponse.languages ?? []).contains { $0.code == "en" })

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

    @Test("Service type resolution accepts case-insensitive CLI names, display names, and preserves instance UUID")
    func caseInsensitiveServiceResolution() {
        let api = LocalAPIService.shared
        #expect(api.resolveServiceTypeID("google") == ServiceType.google.rawValue)
        #expect(api.resolveServiceTypeID("deepl") == ServiceType.deepL.rawValue)
        #expect(api.resolveServiceTypeID("Google") == ServiceType.google.rawValue)
        #expect(
            api.resolveServiceTypeID("customopenai#ABC-123")
                == "\(ServiceType.customOpenAI.rawValue)#ABC-123"
        )
        if let googleMetadata = QueryServiceFactory.shared.metadata(withTypeId: ServiceType.google.rawValue) {
            #expect(api.resolveServiceTypeID(googleMetadata.title) == ServiceType.google.rawValue)
        }
    }

    @Test("CLI protocol NDJSON round-trips batch translate, polish, ocr, records, and anki payloads")
    func extendedProtocolRoundTrip() throws {
        let batchFrame = CLIResponseFrame(
            type: .result,
            translateBatch: [
                CLITranslateItem(
                    serviceType: "DeepL",
                    serviceName: "DeepL",
                    translatedText: "你好",
                    sourceLanguage: "en",
                    targetLanguage: "zh-Hans",
                    htmlStrings: nil,
                    dictionaryEntry: nil,
                    error: nil
                ),
            ]
        )
        let decodedBatch = try JSONDecoder().decode(CLIResponseFrame.self, from: JSONEncoder().encode(batchFrame))
        #expect(decodedBatch.translateBatch?.count == 1)
        #expect(decodedBatch.translateBatch?.first?.translatedText == "你好")

        let polishFrame = CLIResponseFrame(
            type: .result,
            aiTool: CLIAIToolResult(
                text: "Better sentence.",
                sourceLanguage: "en",
                serviceType: "Polishing",
                serviceName: "Polishing"
            )
        )
        let decodedPolish = try JSONDecoder().decode(CLIResponseFrame.self, from: JSONEncoder().encode(polishFrame))
        #expect(decodedPolish.aiTool?.text == "Better sentence.")

        let ankiFrame = CLIResponseFrame(
            type: .result,
            anki: CLIAnkiResult(ok: true, message: "Added", serviceType: "Apple", translatedText: "你好")
        )
        let decodedAnki = try JSONDecoder().decode(CLIResponseFrame.self, from: JSONEncoder().encode(ankiFrame))
        #expect(decodedAnki.anki?.ok == true)
    }

    @Test("CLIServer handles favorites records CRUD and CSV export over UDS")
    func serverRecordsOverUDS() throws {
        let originalFavorites = Defaults[.favorites]
        defer {
            Defaults[.favorites] = originalFavorites
        }
        Defaults[.favorites] = []

        let socketPath = "/tmp/ed-rec-\(UUID().uuidString.prefix(8)).sock"
        let server = CLIServer(socketPath: socketPath)
        defer {
            server.stop()
            unlink(socketPath)
        }
        try #require(server.start())

        let addResp = try sendRequest(
            CLIRequest(
                cmd: .records,
                records: CLIRecordsPayload(
                    category: .favorites,
                    operation: .add,
                    text: "serendipity",
                    fromLanguage: "en",
                    toLanguage: "zh-Hans",
                    translatedResult: "意外发现"
                )
            ),
            to: socketPath
        )
        #expect(addResp.type == .result)
        #expect(addResp.records?.action?.ok == true)

        let listResp = try sendRequest(
            CLIRequest(
                cmd: .records,
                records: CLIRecordsPayload(category: .favorites, operation: .list, search: "seren", limit: 5)
            ),
            to: socketPath
        )
        #expect(listResp.records?.records?.count == 1)
        #expect(listResp.records?.records?.first?.queryText == "serendipity")

        let csvResp = try sendRequest(
            CLIRequest(
                cmd: .records,
                records: CLIRecordsPayload(category: .favorites, operation: .exportCSV)
            ),
            to: socketPath
        )
        #expect(csvResp.records?.csv?.contains("serendipity") == true)

        let invalidRemoveResp = try sendRequest(
            CLIRequest(
                cmd: .records,
                records: CLIRecordsPayload(category: .favorites, operation: .remove, id: "not-a-uuid")
            ),
            to: socketPath
        )
        #expect(invalidRemoveResp.type == .error)
        #expect(invalidRemoveResp.error?.code == .invalidInput)

        let removeResp = try sendRequest(
            CLIRequest(
                cmd: .records,
                records: CLIRecordsPayload(category: .favorites, operation: .remove, text: "serendipity")
            ),
            to: socketPath
        )
        #expect(removeResp.records?.action?.ok == true)
        #expect(Defaults[.favorites].isEmpty)
    }

    @Test("AI tool prompt override preserves polishing, summary, and explain prompts on other AI providers")
    func aiToolPromptOverridePreservesToolInstructions() throws {
        let api = LocalAPIService.shared
        let query = ChatQueryParam(
            text: "This sentence need better grammar.",
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            queryType: .translation,
            enableSystemPrompt: true
        )

        let cases: [(CLICommand, String)] = [
            (.polish, "Polish the following"),
            (.summary, "summarize the following"),
            (.explain, "explain the following"),
        ]

        for (toolType, expectedFragment) in cases {
            let provider = try api.resolveAIToolService(command: toolType, requested: "openai")
            let messages = provider.chatMessageDicts(query)
            #expect(messages.count >= 2)
            #expect(messages.last?.content.contains(expectedFragment) == true)
        }
    }

    @Test("Reject incompatible AI and speech providers before dispatch")
    func incompatibleProviders() throws {
        let socketPath = "/tmp/ed-tools-\(UUID().uuidString.prefix(8)).sock"
        let server = CLIServer(socketPath: socketPath)
        defer { server.stop() }
        try #require(server.start())

        for name in ["Polishing", "Doubao", "DeepL"] {
            let payload = CLIAIToolPayload(text: "Hello", sourceLanguage: "en", serviceType: name, stream: false)
            let response = try sendRequest(CLIRequest(cmd: .summary, aiTool: payload), to: socketPath)
            #expect(response.error?.code == .unsupportedService)
        }
        let speech = CLISpeakPayload(text: "Hello", language: "en", serviceType: "DeepL", wait: false)
        let response = try sendRequest(CLIRequest(cmd: .speak, speak: speech), to: socketPath)
        #expect(response.error?.code == .unsupportedService)

        for invalid in [
            CLISpeakPayload(text: "Hello", language: "en", serviceType: "mili-tts", rate: 2, wait: true),
            CLISpeakPayload(text: "Hello", language: "en", serviceType: "mili-tts", voice: "unknown", wait: false),
            CLISpeakPayload(text: "Hello", language: "en", serviceType: "youdao", voice: "suqing", wait: false),
        ] {
            let result = try sendRequest(CLIRequest(cmd: .speak, speak: invalid), to: socketPath)
            #expect(result.error?.code == .invalidInput)
        }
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
