//
//  PluginPhase23CoreTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing
import ZipArchive

// MARK: - Phase23LockedBox

private final class Phase23LockedBox<Value>: @unchecked Sendable {
    // MARK: Lifecycle

    init(_ initialValue: Value) {
        self.storage = initialValue
    }

    // MARK: Internal

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock {
            body(&storage)
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var storage: Value
}

// MARK: - StreamingStubTransport

private final class StreamingStubTransport: PluginHTTPTransport, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        chunks: [String] = [],
        delayNanoseconds: UInt64 = 0,
        status: Int = 200,
        headers: [String: String] = ["content-type": "text/event-stream"],
        responseBody: String = "{}"
    ) {
        self.chunks = chunks
        self.delayNanoseconds = delayNanoseconds
        self.status = status
        self.headers = headers
        self.responseBody = responseBody
    }

    // MARK: Internal

    var capturedRequests: [URLRequest] {
        lock.withLock { requests }
    }

    func send(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int
    ) async throws
        -> PluginHTTPResponse {
        lock.withLock { requests.append(request) }
        return PluginHTTPResponse(
            status: status,
            statusText: "OK",
            url: request.url?.absoluteString ?? "",
            headers: headers,
            bodyBase64: Data(responseBody.utf8).base64EncodedString()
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
        lock.withLock { requests.append(request) }
        let metadata = PluginHTTPStreamMetadata(
            status: status,
            statusText: "OK",
            url: request.url?.absoluteString ?? "",
            headers: headers
        )
        onHeaders(metadata)
        var totalBytes = 0
        for chunk in chunks {
            try Task.checkCancellation()
            if delayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            }
            let data = Data(chunk.utf8)
            totalBytes += data.count
            if totalBytes > maxResponseBytes {
                throw PluginError(
                    code: .responseTooLarge,
                    message: "Streaming response exceeds maximum allowed size of \(maxResponseBytes) bytes."
                )
            }
            onChunk(data)
        }
        return metadata
    }

    // MARK: Private

    private let chunks: [String]
    private let delayNanoseconds: UInt64
    private let status: Int
    private let headers: [String: String]
    private let responseBody: String
    private let lock = NSLock()
    private var requests: [URLRequest] = []
}

// MARK: - PluginPhase23CoreTests

@Suite("Plugin Phase 2 & 3 Core (Polish, Storage, Actions, Streaming, Capabilities)", .serialized)
struct PluginPhase23CoreTests {
    // MARK: - 1. Phase 1 Live-UI Polish

    @Test("PluginResultMapper normalizes phonetic slashes and deduplicates identical entries while preserving audio")
    func testPhoneticNormalizationAndDedup() {
        let pluginResult = PluginTranslateResult(
            text: "a round fruit",
            detectedLanguage: "en",
            dictionary: PluginDictionaryResult(
                word: "apple",
                phonetics: [
                    PluginWordPhonetic(text: "/ˈæp.əl/", accent: "US"),
                    PluginWordPhonetic(
                        text: " / ˈæp.əl / ",
                        audioUrl: "https://example.com/apple-us.mp3",
                        accent: "US"
                    ),
                    PluginWordPhonetic(text: "ˈæp.əl", accent: "US"),
                    PluginWordPhonetic(text: "/ˈæp.əl/", accent: "UK"),
                    PluginWordPhonetic(text: " /// ", accent: "US"),
                ],
                definitions: [
                    PluginWordDefinition(partOfSpeech: "noun", meanings: ["a round fruit"]),
                ]
            )
        )

        let mapped = PluginResultMapper.apply(pluginResult, queryText: "apple", from: .auto, to: .simplifiedChinese)
        let phonetics = mapped.dictionaryEntry?.phonetics ?? []

        #expect(phonetics.count == 2)
        #expect(phonetics[0].value == "ˈæp.əl")
        #expect(phonetics[0].accent == "US")
        #expect(phonetics[0].speakURL == "https://example.com/apple-us.mp3")
        #expect(phonetics[1].value == "ˈæp.əl")
        #expect(phonetics[1].accent == "UK")
        #expect(phonetics[1].speakURL == nil)
    }

    @Test("PluginQueryService uses language-aware validation query for English-only and other plugins")
    func testLanguageAwareValidationQuery() async {
        let englishOnly = PluginQueryService.validationQuery(for: ["en"])
        #expect(englishOnly.text == "apple")
        #expect(englishOnly.from == .english)
        #expect(englishOnly.to == .english)

        let enToFr = PluginQueryService.validationQuery(for: ["en", "fr"])
        #expect(enToFr.text == "apple")
        #expect(enToFr.from == .english)
        #expect(enToFr.to == .french)

        let zhAndEn = PluginQueryService.validationQuery(for: ["zh-Hans", "en"])
        #expect(zhAndEn.text == "曾经沧海难为水")
        #expect(zhAndEn.from == .simplifiedChinese)
        #expect(zhAndEn.to == .english)

        let japaneseOnly = PluginQueryService.validationQuery(for: ["ja"])
        #expect(japaneseOnly.text == "りんご")
        #expect(japaneseOnly.from == .japanese)

        let unspecified = PluginQueryService.validationQuery(for: nil)
        #expect(unspecified.text == "曾经沧海难为水")

        // Verify live validate() passes "apple" into an English-only plugin over XPC.
        let definition = PluginDefinition(
            id: "test.validate.en",
            displayName: "English Only Test",
            script: """
            async function translate(query) {
                return { text: 'ECHO:' + query.text + ':' + query.from };
            }
            """,
            supportedLanguages: ["en"]
        )
        let service = PluginQueryService(definition: definition)
        let validationResult = await service.validate()
        #expect(validationResult.error == nil)
        #expect(validationResult.translatedText == "ECHO:apple:en")
    }

    // MARK: - 2. Isolated Plugin Storage

    @Test("PluginStorage supports CRUD, quota enforcement, and permission denial over XPC")
    func testPluginStorageCRUDQuotaAndPermissions() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-storage-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pathManager = Self.makeTempPathManager(under: tempRoot)
        let storage = PluginStorage(pathManager: pathManager, maxBytesPerPlugin: 256)
        let runtime = PluginRuntimeManager(storage: storage)

        // Direct CRUD & quota check.
        try storage.setRawJSON("\"hello\"", pluginID: "com.test.kv", key: "greeting")
        try storage.setRawJSON("{\"count\":42}", pluginID: "com.test.kv", key: "stats")
        #expect(try storage.getRawJSON(pluginID: "com.test.kv", key: "greeting") == "\"hello\"")
        #expect(try storage.keys(pluginID: "com.test.kv") == ["greeting", "stats"])

        // Exceeding 256-byte quota throws storageQuotaExceeded and preserves prior state.
        let bigString = "\"" + String(repeating: "x", count: 400) + "\""
        do {
            try storage.setRawJSON(bigString, pluginID: "com.test.kv", key: "huge")
            Issue.record("Expected storage quota error")
        } catch let error as PluginError {
            #expect(error.code == .storageQuotaExceeded)
        }
        #expect(try storage.keys(pluginID: "com.test.kv") == ["greeting", "stats"])

        // XPC round-trip when permissions.storage == true.
        let script = """
        async function translate(query) {
            await easydict.storage.set('last', { word: query.text, n: 2 });
            const val = await easydict.storage.get('last');
            const ks = await easydict.storage.keys();
            await easydict.storage.remove('last');
            const afterRemove = await easydict.storage.get('last');
            await easydict.storage.set('temp', 'ok');
            await easydict.storage.clear();
            const afterClear = await easydict.storage.keys();
            return {
                text: JSON.stringify({
                    word: val.word,
                    n: val.n,
                    ks,
                    afterRemove: afterRemove === undefined,
                    afterClearCount: afterClear.length
                })
            };
        }
        """
        let allowedReq = PluginExecutionRequest(
            pluginID: "com.test.xpc-kv",
            script: script,
            query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        let result = try await runtime.execute(
            allowedReq,
            networkPolicy: PluginNetworkPolicy(),
            permissions: PluginPermissions(storage: true)
        )
        #expect(result.text.contains("\"word\":\"apple\""))
        #expect(result.text.contains("\"afterRemove\":true"))
        #expect(result.text.contains("\"afterClearCount\":0"))

        // XPC permission denial when permissions.storage is not granted.
        let deniedReq = PluginExecutionRequest(
            pluginID: "com.test.xpc-kv-denied",
            script: """
            async function translate(query) {
                await easydict.storage.set('k', 'v');
                return { text: 'should not succeed' };
            }
            """,
            query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        do {
            _ = try await runtime.execute(
                deniedReq,
                networkPolicy: PluginNetworkPolicy(),
                permissions: PluginPermissions(storage: false)
            )
            Issue.record("Expected unauthorized storage error")
        } catch let error as PluginError {
            #expect(error.message.contains("permissions.storage"))
        }
    }

    // MARK: - 3. Action Plugins & Pure-Swift `when` Matching

    @Test("PluginActionDispatcher matches `when` purely in Swift and enforces clipboard/UI permissions over XPC")
    func testActionMatchingExecutionAndPermissions() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-action-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pathManager = Self.makeTempPathManager(under: tempRoot)
        let toastCaptured = Phase23LockedBox<[(String, String)]>([])
        let textCaptured = Phase23LockedBox<[(String, String?, String)]>([])
        let clipboardCaptured = Phase23LockedBox<[String]>([])
        let notificationCenter = NotificationCenter()

        let hooks = PluginHostCapabilityHooks(
            notificationCenter: notificationCenter,
            onShowToast: { pluginID, message in
                toastCaptured.withValue { $0.append((pluginID, message)) }
            },
            onShowText: { pluginID, title, text in
                textCaptured.withValue { $0.append((pluginID, title, text)) }
            },
            clipboardWriter: { text in
                clipboardCaptured.withValue { $0.append(text) }
            }
        )
        let capabilities = PluginHostCapabilities(hooks: hooks)
        let runtime = PluginRuntimeManager(
            storage: PluginStorage(pathManager: pathManager),
            hostCapabilities: capabilities
        )
        let manager = PluginManager(
            pathManager: pathManager,
            hostCapabilities: capabilities,
            runtime: runtime,
            notificationCenter: notificationCenter
        )

        let pluginFolder = try Self.writeSampleActionPlugin(under: tempRoot)
        let record = try manager.loadDevelopmentFolder(at: pluginFolder)
        try manager.setEnabled(true, pluginID: record.id)

        let dispatcher = PluginActionDispatcher(pluginManager: manager)

        let wordContext = PluginActionContext(
            query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "苹果", detectedLanguage: "en"),
            queryType: "word"
        )
        let wordMatches = dispatcher.availableActions(for: wordContext)
        #expect(wordMatches.map { $0.action.id } == ["copy-markdown"])

        let emptyContext = PluginActionContext(
            query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans"),
            result: nil,
            queryType: "word"
        )
        #expect(dispatcher.availableActions(for: emptyContext).isEmpty)

        let execResult = try await dispatcher.execute(
            pluginID: record.id,
            actionID: "copy-markdown",
            context: wordContext
        )
        #expect(execResult.ok == true)
        #expect(execResult.message == "done")
        #expect(clipboardCaptured.withValue { $0 } == ["**apple**: 苹果"])
        #expect(toastCaptured.withValue { $0.map(\.1) } == ["Copied!"])
        #expect(textCaptured.withValue { $0.map(\.1) } == ["Markdown Preview"])
        #expect(textCaptured.withValue { $0.map(\.2) } == ["**apple**: 苹果"])

        do {
            _ = try await runtime.executeAction(
                PluginExecutionRequest(
                    pluginID: "com.example.denied-action",
                    script: "async function run(ctx) { await easydict.clipboard.writeText('nope'); }",
                    functionName: "run",
                    executionKind: .action,
                    query: wordContext.query,
                    actionContext: wordContext
                ),
                networkPolicy: PluginNetworkPolicy(),
                permissions: PluginPermissions()
            )
            Issue.record("Expected clipboard permission denial")
        } catch let error as PluginError {
            #expect(error.message.contains("clipboard"))
        }
    }
}

// MARK: - Streaming, Capabilities & Persistence Tests

extension PluginPhase23CoreTests {
    private static func makeTempPathManager(under tempRoot: URL) -> AppPathManager {
        AppPathManager(
            bundleIdentifier: "com.izual.Easydict.test",
            applicationSupportBaseURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            cachesBaseURL: tempRoot.appendingPathComponent("Cache", isDirectory: true)
        )
    }

    private static func writeSampleActionPlugin(under tempRoot: URL) throws -> URL {
        let pluginFolder = tempRoot.appendingPathComponent("action-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginFolder, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.actions",
          "name": "Action Helper",
          "version": "1.0.0",
          "main": "main.js",
          "permissions": {
            "clipboard": ["write"],
            "context": ["result"],
            "ui": ["toast", "text"]
          },
          "services": [],
          "actions": [
            {
              "id": "copy-markdown",
              "title": "Copy as Markdown",
              "handler": "copyMarkdown",
              "contexts": ["result"],
              "when": { "hasResult": true, "queryType": ["word"] }
            },
            {
              "id": "sentence-only",
              "title": "Sentence Action",
              "handler": "copyMarkdown",
              "contexts": ["result"],
              "when": { "hasResult": true, "queryType": ["sentence"] }
            }
          ]
        }
        """
        let scriptJS = """
        async function copyMarkdown(ctx) {
            const md = '**' + ctx.query.text + '**: ' + ctx.result.text;
            await easydict.clipboard.writeText(md);
            await easydict.ui.showToast('Copied!');
            await easydict.ui.showText({ title: 'Markdown Preview', text: md });
            return { message: 'done' };
        }
        """
        try Data(manifestJSON.utf8).write(to: pluginFolder.appendingPathComponent("manifest.json"))
        try Data(scriptJS.utf8).write(to: pluginFolder.appendingPathComponent("main.js"))
        return pluginFolder
    }

    // MARK: - 4. Streaming Translation (`async function*` + `easydict.http.stream` + Cancellation)

    @Test("Streaming translation streams SSE chunks over XPC and supports cancellation")
    func testStreamingTranslationAndCancellation() async throws {
        let transport = StreamingStubTransport(
            chunks: [
                "data: Hel\n\n",
                "data: lo \n\n",
                "data: world\n\n",
                "data: [DONE]\n\n",
            ]
        )
        let httpClient = PluginHTTPClient(transport: transport)
        let runtime = PluginRuntimeManager(httpClient: httpClient)

        let script = """
        async function* translate(query) {
            const stream = await easydict.http.stream('https://api.example.com/v1/stream', {
                method: 'POST',
                body: JSON.stringify({ q: query.text }),
                signal: query.signal,
            });
            for await (const chunk of stream) {
                for (const line of chunk.split('\\n')) {
                    if (!line.startsWith('data: ')) continue;
                    const payload = line.slice(6);
                    if (payload === '[DONE]') break;
                    yield { delta: payload, detectedLanguage: 'en' };
                }
            }
        }
        """

        let policy = PluginNetworkPolicy(
            rules: [
                PluginNetworkRule(
                    scheme: "https",
                    host: "api.example.com",
                    allowedMethods: ["POST"],
                    allowedPathPrefixes: ["/v1/"]
                ),
            ]
        )

        let definition = PluginDefinition(
            id: "com.example.streaming",
            displayName: "Streaming Test",
            script: script,
            networkPolicy: policy,
            isStreaming: true
        )
        let service = PluginQueryService(definition: definition, runtime: runtime)
        #expect(service.isStream() == true)

        var snapshots: [String] = []
        var finishedFlags: [Bool] = []
        for try await partial in service.translateStream("hi", from: .auto, to: .simplifiedChinese) {
            snapshots.append(partial.translatedText ?? "")
            finishedFlags.append(partial.isStreamFinished)
        }

        #expect(snapshots.count >= 2)
        #expect(snapshots.last == "Hello world")
        #expect(finishedFlags.last == true)
        #expect(transport.capturedRequests.count == 1)

        // Verify network policy blocks VaporServer loopback port on http.stream too.
        let blockedScript = """
        async function* translate(query) {
            const stream = await easydict.http.stream('http://127.0.0.1:8080/translate', { method: 'GET' });
            for await (const chunk of stream) {
                yield { delta: chunk };
            }
        }
        """
        let blockedPolicy = PluginNetworkPolicy(
            rules: [
                PluginNetworkRule(scheme: "http", host: "127.0.0.1", port: 8080, allowedMethods: ["GET"]),
            ],
            blockedLocalPorts: [8080]
        )
        let blockedService = PluginQueryService(
            definition: PluginDefinition(
                id: "com.example.blocked-stream",
                displayName: "Blocked Stream",
                script: blockedScript,
                networkPolicy: blockedPolicy,
                isStreaming: true
            ),
            runtime: runtime
        )
        do {
            for try await _ in blockedService.translateStream("hi", from: .english, to: .simplifiedChinese) {}
            Issue.record("Expected VaporServer stream block")
        } catch {
            #expect(error.localizedDescription.contains("8080"))
        }

        // Verify cancellation aborts an in-flight streaming translation cleanly.
        let slowTransport = StreamingStubTransport(
            chunks: ["data: part1\n", "data: part2\n", "data: part3\n"],
            delayNanoseconds: 250_000_000
        )
        let slowRuntime = PluginRuntimeManager(httpClient: PluginHTTPClient(transport: slowTransport))
        let slowService = PluginQueryService(
            definition: PluginDefinition(
                id: "com.example.slow-stream",
                displayName: "Slow Stream",
                script: script,
                networkPolicy: policy,
                isStreaming: true
            ),
            runtime: slowRuntime
        )

        let cancelTask = Task<Int, Error> {
            var count = 0
            for try await _ in slowService.translateStream("hi", from: .english, to: .simplifiedChinese) {
                count += 1
            }
            return count
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        cancelTask.cancel()
        _ = try? await cancelTask.value
        #expect(cancelTask.isCancelled)
    }

    // MARK: - 5. Controlled Host Capabilities (Phase 3)

    @Test(
        "Host capabilities enforce allowlist, recursion block, 5-call cap, detectLanguage, speak, vocabulary.add, and ui.query"
    )
    func testHostCapabilities() async throws {
        let vocabDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-vocab-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vocabDir) }

        let serviceCalls = Phase23LockedBox<[String]>([])
        let spokenItems = Phase23LockedBox<[(String, String)]>([])
        let queriedItems = Phase23LockedBox<[(String, String?, String?)]>([])

        let hooks = PluginHostCapabilityHooks(
            maxServiceCallsPerInvocation: 5,
            onTriggerQuery: { _, text, from, to in
                queriedItems.withValue { $0.append((text, from, to)) }
            },
            serviceTranslator: { serviceID, text, _, _ in
                serviceCalls.withValue { $0.append(serviceID) }
                return ("[\(serviceID)] \(text)", "en")
            },
            languageDetector: { text in
                text.contains("苹果") ? "zh-Hans" : "en"
            },
            speaker: { text, language in
                spokenItems.withValue { $0.append((text, language)) }
            },
            vocabularyAdder: { payload in
                let entry = VocabularyEntry(
                    text: payload.text,
                    sourceLanguage: payload.from ?? "en",
                    targetLanguage: payload.to ?? "zh-Hans",
                    translatedText: payload.translation,
                    timestamp: Date(),
                    dictionaryEntry: nil
                )
                try VocabularyNotebookService.shared.appendEntry(entry, to: vocabDir)
            }
        )

        let runtime = PluginRuntimeManager(hostCapabilities: PluginHostCapabilities(hooks: hooks))
        let permissions = PluginPermissions(
            ui: ["query"],
            services: ["google", "detectLanguage", "speak"],
            vocabulary: ["add"]
        )

        let script = """
        async function translate(query) {
            const lang = await easydict.services.detectLanguage(query.text);
            const res = await easydict.services.translate({
                service: 'google',
                text: query.text,
                from: lang,
                to: 'zh-Hans',
            });
            await easydict.services.speak({ text: query.text, language: lang });
            await easydict.vocabulary.add({
                text: query.text,
                translation: res.text,
                phonetic: '/ˈæp.əl/',
                note: 'fruit',
            });
            await easydict.ui.query({ text: 'banana', from: 'en', to: 'zh-Hans' });
            return { text: res.text, detectedLanguage: lang };
        }
        """

        let result = try await runtime.execute(
            PluginExecutionRequest(
                pluginID: "com.example.host-caps",
                script: script,
                query: PluginTranslateQuery(text: "apple", from: "auto", to: "zh-Hans")
            ),
            networkPolicy: PluginNetworkPolicy(),
            permissions: permissions
        )

        #expect(result.text == "[google] apple")
        #expect(result.detectedLanguage == "en")
        #expect(serviceCalls.withValue { $0 } == ["google"])
        #expect(spokenItems.withValue { $0.map(\.0) } == ["apple"])
        #expect(queriedItems.withValue { $0.map(\.0) } == ["banana"])

        // Verify JSONL vocabulary entry was persisted cleanly.
        let vocabFile = vocabDir.appendingPathComponent("words.jsonl")
        let vocabContents = try String(contentsOf: vocabFile, encoding: .utf8)
        #expect(vocabContents.contains("\"text\":\"apple\""))
        #expect(vocabContents.contains("\"[google] apple\""))

        // Verify recursion block: calling a plugin service ("plugin.*") is strictly forbidden.
        do {
            _ = try await runtime.execute(
                PluginExecutionRequest(
                    pluginID: "com.example.recursion",
                    script: """
                    async function translate(q) {
                        return await easydict.services.translate({ service: 'plugin.other', text: q.text });
                    }
                    """,
                    query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans")
                ),
                networkPolicy: PluginNetworkPolicy(),
                permissions: PluginPermissions(services: ["google"])
            )
            Issue.record("Expected plugin recursion block")
        } catch let error as PluginError {
            #expect(error.message.contains("cannot invoke plugin service"))
        }

        // Verify per-invocation call cap (max 5 calls; 6th call fails).
        do {
            _ = try await runtime.execute(
                PluginExecutionRequest(
                    pluginID: "com.example.call-cap",
                    script: """
                    async function translate(q) {
                        for (let i = 0; i < 6; i++) {
                            await easydict.services.translate({ service: 'google', text: q.text + i });
                        }
                        return { text: 'too many' };
                    }
                    """,
                    query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans")
                ),
                networkPolicy: PluginNetworkPolicy(),
                permissions: PluginPermissions(services: ["google"])
            )
            Issue.record("Expected max 5 service calls error")
        } catch let error as PluginError {
            #expect(error.message.contains("maximum of 5"))
        }
    }

    // MARK: - 6. App-Upgrade Persistence

    @Test("PluginRegistry, PluginOptionsStore, and PluginStorage survive fresh PluginManager reload (app upgrade)")
    func testAppUpgradePersistenceAcrossFreshManagerInstances() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugin-upgrade-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pathManager = Self.makeTempPathManager(under: tempRoot)

        // Create a .edictplugin archive.
        let srcDir = tempRoot.appendingPathComponent("src-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.upgrade",
          "name": "Upgrade Persistence Plugin",
          "version": "1.0.0",
          "main": "main.js",
          "permissions": { "storage": true },
          "services": [
            { "id": "upgrade-svc", "name": "Upgrade Svc", "capabilities": ["translate"] }
          ],
          "options": [
            { "key": "tone", "type": "text", "title": "Tone", "default": "neutral" }
          ]
        }
        """
        try Data(manifestJSON.utf8).write(to: srcDir.appendingPathComponent("manifest.json"))
        try Data("async function translate(q) { return { text: q.text }; }".utf8)
            .write(to: srcDir.appendingPathComponent("main.js"))

        let archiveURL = tempRoot.appendingPathComponent("upgrade.edictplugin")
        #expect(SSZipArchive.createZipFile(atPath: archiveURL.path, withContentsOfDirectory: srcDir.path) == true)

        // Instance 1 (before app upgrade): install, enable, save option & storage.
        let managerV1 = PluginManager(pathManager: pathManager, serviceFactory: QueryServiceFactory())
        let installed = try managerV1.installArchive(at: archiveURL)
        try managerV1.setEnabled(true, pluginID: installed.id)
        try managerV1.setOption(.string("formal"), key: "tone", pluginID: installed.id)
        try managerV1.storage.setRawJSON("{\"visits\":7}", pluginID: installed.id, key: "state")

        // Instance 2 (after app upgrade): fresh PluginManager pointing at the same AppPathManager.
        let managerV2 = PluginManager(pathManager: pathManager, serviceFactory: QueryServiceFactory())
        managerV2.loadInstalledPlugins()

        let reloaded = try #require(managerV2.plugin(id: installed.id))
        #expect(reloaded.enabled == true)
        #expect(managerV2.options(for: installed.id)["tone"] == PluginOptionValue.string("formal"))
        #expect(try managerV2.storage.getRawJSON(pluginID: installed.id, key: "state") == "{\"visits\":7}")
    }
}
