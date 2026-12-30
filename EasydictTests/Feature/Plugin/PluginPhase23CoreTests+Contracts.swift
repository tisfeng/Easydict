//
//  PluginPhase23CoreTests+Contracts.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - SDK Contract & Security Regression Tests

extension PluginPhase23CoreTests {
    @Test("Manifest supports boolean permissions, query-result context, and paragraph queryType")
    func testManifestBooleanPermissionsAndSDKContexts() throws {
        let manifestJSON = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.sdk-contract",
          "name": "SDK Contract Action",
          "version": "1.0.0",
          "main": "main.js",
          "permissions": {
            "storage": true,
            "clipboard": true,
            "context": true,
            "ui": true,
            "services": true,
            "vocabulary": true
          },
          "services": [],
          "actions": [
            {
              "id": "save-word",
              "title": "Save Word",
              "handler": "saveWord",
              "contexts": ["query-result"],
              "when": { "hasResult": true, "queryType": ["word", "paragraph"] }
            }
          ]
        }
        """
        let manifest = try PluginManifestValidator.decodeAndValidate(from: Data(manifestJSON.utf8))
        let perms = try #require(manifest.permissions)
        #expect(perms.allowsStorage == true)
        #expect(perms.allowsClipboard("write") == true)
        #expect(perms.allowsUI("toast") == true)
        #expect(perms.allowsUI("text") == true)
        #expect(perms.allowsUI("query") == true)
        #expect(perms.allowsVocabulary("add") == true)
        #expect(perms.allowsService("google") == true)
        #expect(perms.allowsService("detectLanguage") == true)
        #expect(perms.allowsService("plugin.evil") == false)

        let action = try #require(manifest.actions?.first)
        let paragraphCtx = PluginActionContext(
            query: PluginTranslateQuery(text: "A paragraph.", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "一段话。"),
            queryType: "paragraph"
        )
        #expect(PluginActionDispatcher.matches(action, context: paragraphCtx) == true)
    }

    @Test("Unmodified vocabulary-action example installs without services and executes save-word over XPC")
    func testUnmodifiedVocabularyActionExampleEndToEnd() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocab-example-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pathManager = AppPathManager(
            bundleIdentifier: "com.izual.Easydict.test",
            applicationSupportBaseURL: tempRoot.appendingPathComponent("AppSupport", isDirectory: true),
            cachesBaseURL: tempRoot.appendingPathComponent("Cache", isDirectory: true)
        )
        let storage = PluginStorage(pathManager: pathManager)
        let toastCaptured = ContractLockedBox<[(String, String)]>([])
        let notificationCenter = NotificationCenter()
        let hooks = PluginHostCapabilityHooks(
            notificationCenter: notificationCenter,
            onShowToast: { pluginID, message in
                toastCaptured.withValue { $0.append((pluginID, message)) }
            }
        )
        let capabilities = PluginHostCapabilities(hooks: hooks)
        let runtime = PluginRuntimeManager(storage: storage, hostCapabilities: capabilities)
        let manager = PluginManager(
            pathManager: pathManager,
            hostCapabilities: capabilities,
            runtime: runtime,
            notificationCenter: notificationCenter
        )

        let exampleDir = try TestPluginEnvironment.examplesRootURL()
            .appendingPathComponent("vocabulary-action", isDirectory: true)
        let manifestData = try Data(contentsOf: exampleDir.appendingPathComponent("manifest.json"))
        let manifest = try PluginManifestValidator.decodeAndValidate(from: manifestData)
        #expect(manifest.services.isEmpty)
        #expect(manifest.actions?.map(\.id) == ["save-word"])

        let record = try manager.loadDevelopmentFolder(at: exampleDir)
        try manager.setEnabled(true, pluginID: record.id)

        let dispatcher = PluginActionDispatcher(pluginManager: manager)
        let context = PluginActionContext(
            query: PluginTranslateQuery(text: "serendipity", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "意外发现珍奇事物的运气", detectedLanguage: "en"),
            queryType: "word"
        )

        let matches = dispatcher.availableActions(for: context)
        #expect(matches.map(\.action.id) == ["save-word"])

        let outcome = try await dispatcher.execute(
            pluginID: record.id,
            actionID: "save-word",
            context: context
        )
        #expect(outcome.ok == true)
        #expect(toastCaptured.withValue { $0.map(\.0) } == [record.id])
        #expect(toastCaptured.withValue { $0.map(\.1) } == ["Saved \"serendipity\" (1 words)"])

        let savedJSON = try #require(try storage.getRawJSON(pluginID: record.id, key: "wordbook"))
        let savedArray = try #require(
            try JSONSerialization.jsonObject(with: Data(savedJSON.utf8)) as? [[String: Any]]
        )
        #expect(savedArray.count == 1)
        #expect(savedArray[0]["word"] as? String == "serendipity")
        #expect(savedArray[0]["translation"] as? String == "意外发现珍奇事物的运气")
        #expect(savedArray[0]["from"] as? String == "en")
        #expect(savedArray[0]["to"] as? String == "zh-Hans")

        // Verify both easydict.d.ts top-level fields and legacy context.query.* fields are exposed in JS.
        let echoResult = try await runtime.executeAction(
            PluginExecutionRequest(
                pluginID: "com.example.action-context-contract",
                script: """
                async function inspectCtx(ctx) {
                    return {
                        message: JSON.stringify({
                            actionId: ctx.actionId,
                            surface: ctx.surface,
                            text: ctx.text,
                            from: ctx.from,
                            to: ctx.to,
                            queryType: ctx.queryType,
                            resultText: ctx.result && ctx.result.text,
                            legacyQueryText: ctx.query && ctx.query.text,
                        })
                    };
                }
                """,
                functionName: "inspectCtx",
                executionKind: .action,
                query: context.query,
                actionContext: PluginActionContext(
                    actionId: "save-word",
                    surface: "query-result",
                    query: context.query,
                    result: context.result,
                    queryType: "word"
                )
            ),
            networkPolicy: PluginNetworkPolicy(),
            permissions: PluginPermissions()
        )
        let payload = try #require(echoResult.message)
        let decoded = try #require(
            try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        )
        #expect(decoded["actionId"] as? String == "save-word")
        #expect(decoded["surface"] as? String == "query-result")
        #expect(decoded["text"] as? String == "serendipity")
        #expect(decoded["from"] as? String == "en")
        #expect(decoded["to"] as? String == "zh-Hans")
        #expect(decoded["queryType"] as? String == "word")
        #expect(decoded["resultText"] as? String == "意外发现珍奇事物的运气")
        #expect(decoded["legacyQueryText"] as? String == "serendipity")
    }

    @Test("easydict.http.stream works directly with `for await` and SDK positional signatures work over XPC")
    func testDirectAsyncIterableStreamAndSDKPositionalSignatures() async throws {
        let transport = DirectStreamStubTransport(chunks: ["data: 你好\n", "data: 世界\n"])
        let vocabCaptured = ContractLockedBox<[PluginVocabularyAddPayload]>([])
        let textCaptured = ContractLockedBox<[(String?, String)]>([])
        let hooks = PluginHostCapabilityHooks(
            onShowText: { _, title, text in textCaptured.withValue { $0.append((title, text)) } },
            serviceTranslator: { serviceID, text, _, _ in ("\(serviceID):\(text)", "en") },
            vocabularyAdder: { payload in vocabCaptured.withValue { $0.append(payload) } }
        )

        let runtime = PluginRuntimeManager(
            httpClient: PluginHTTPClient(transport: transport),
            hostCapabilities: PluginHostCapabilities(hooks: hooks)
        )

        let script = """
        async function* translate(query) {
            await easydict.ui.showToast('Streaming...', 'info');
            await easydict.ui.showText('Preview', 'Header');
            const svc = await easydict.services.translate(query.text, { serviceId: 'google', from: 'en', to: 'zh-Hans' });
            await easydict.vocabulary.add({
                word: query.text,
                translation: svc.text,
                phonetics: [{ text: '/ˈæp.əl/' }],
                notes: 'sdk-note',
                sourceLanguage: 'en',
                targetLanguage: 'zh-Hans',
            });
            for await (const chunk of easydict.http.stream('https://api.example.com/sse', { method: 'GET' })) {
                yield { delta: chunk.replace('data: ', '').trim() };
            }
        }
        """

        let policy = PluginNetworkPolicy(
            rules: [PluginNetworkRule(scheme: "https", host: "api.example.com", allowedMethods: ["GET"])]
        )
        let perms = PluginPermissions(
            ui: ["toast", "text"],
            allowAllBuiltInServices: true,
            vocabulary: ["add"]
        )

        let result = try await runtime.executeStream(
            PluginExecutionRequest(
                pluginID: "com.example.direct-stream",
                script: script,
                query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans")
            ),
            networkPolicy: policy,
            permissions: perms,
            onChunk: { _ in }
        )

        #expect(result.text == "你好世界")
        #expect(textCaptured.withValue { $0.first?.0 } == "Preview")
        #expect(textCaptured.withValue { $0.first?.1 } == "Header")
        let vocab = try #require(vocabCaptured.withValue { $0.first })
        #expect(vocab.text == "apple")
        #expect(vocab.translation == "google:apple")
        #expect(vocab.phonetic == "/ˈæp.əl/")
        #expect(vocab.note == "sdk-note")
    }

    @Test("UTF-8 multi-byte chunk boundary helper never splits CJK characters across 4 KB flush boundaries")
    func testUTF8SafePrefixLengthPreservesMultiByteSequences() {
        // "你" is 3 bytes in UTF-8: [0xE4, 0xBD, 0xA0].
        let complete = Data("hello你".utf8)
        #expect(URLSessionPluginHTTPTransport.utf8SafePrefixLength(in: complete) == complete.count)

        // Drop the last byte -> 2-byte incomplete prefix of "你".
        let truncated1 = complete.dropLast(1)
        #expect(URLSessionPluginHTTPTransport.utf8SafePrefixLength(in: Data(truncated1)) == 5)

        // Drop the last 2 bytes -> 1-byte incomplete leading byte of "你".
        let truncated2 = complete.dropLast(2)
        #expect(URLSessionPluginHTTPTransport.utf8SafePrefixLength(in: Data(truncated2)) == 5)
    }

    @Test("Real LocalAPIService rejects plugin services in CLI batch translation, Anki, and executeTranslation")
    func testRealLocalAPIServiceRejectsPluginsForCLI() async throws {
        let pluginID = "com.example.cliguard.\(UUID().uuidString.prefix(8).lowercased())"
        let serviceType = ServiceType(rawValue: "plugin.\(pluginID)")
        let registration = DynamicServiceRegistration(
            serviceType: serviceType,
            title: "CLI Guard Test Plugin",
            apiKeyRequirement: .none,
            isStream: false,
            allowsMultipleInstances: false,
            makeService: {
                PluginQueryService(
                    definition: PluginDefinition(
                        id: pluginID,
                        displayName: "CLI Guard Test Plugin",
                        script: "async function translate(q) { return { text: 'SHOULD_NOT_RUN' }; }"
                    )
                )
            }
        )
        QueryServiceFactory.shared.registerDynamicService(registration)
        defer { QueryServiceFactory.shared.unregisterDynamicService(serviceType: serviceType) }

        let batchPayload = CLITranslatePayload(
            text: "hello",
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            serviceTypes: [serviceType.rawValue],
            stream: false,
            recordVocabulary: false
        )
        let batchItems = try await LocalAPIService.shared.translateBatchForCLI(payload: batchPayload)
        #expect(batchItems.count == 1)
        #expect(batchItems[0].translatedText == nil)
        #expect(batchItems[0].error != nil)

        let ankiPayload = CLIAnkiPayload(
            text: "hello",
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            serviceType: serviceType.rawValue
        )
        await #expect(throws: LocalAPIError.self) {
            _ = try await LocalAPIService.shared.addToAnki(payload: ankiPayload)
        }

        let service = try #require(QueryServiceFactory.shared.service(withTypeId: serviceType.rawValue))
        let req = TranslationRequest(
            text: "hello",
            sourceLanguage: "en",
            targetLanguage: "zh-Hans",
            serviceType: serviceType.rawValue
        )
        await #expect(throws: LocalAPIError.self) {
            _ = try await LocalAPIService.shared.executeTranslation(
                service: service,
                request: req,
                stream: false,
                recordVocabulary: false,
                invocationSource: .cli,
                onChunk: { _ in }
            )
        }
    }

    @Test("QueryServiceFactory resolves public lowercase built-in IDs and excludes plugins")
    func testBuiltInServicePublicIDResolution() throws {
        #expect(QueryServiceFactory.shared.builtInServiceType(matchingPublicID: "google") == .google)
        #expect(QueryServiceFactory.shared.builtInServiceType(matchingPublicID: "Google") == .google)
        #expect(QueryServiceFactory.shared.builtInServiceType(matchingPublicID: "apple") == .apple)
        #expect(QueryServiceFactory.shared.builtInServiceType(matchingPublicID: "bing") == .bing)
        #expect(QueryServiceFactory.shared.builtInService(matchingPublicID: "google") is GoogleService)
        #expect(QueryServiceFactory.shared.builtInService(matchingPublicID: "apple") is AppleService)
        #expect(QueryServiceFactory.shared.builtInService(matchingPublicID: "bing") is BingService)

        // Dynamic plugin services must never be resolved as built-in services.
        let pluginType = ServiceType(rawValue: "plugin.com.example.nonbuiltin")
        QueryServiceFactory.shared.registerDynamicService(
            DynamicServiceRegistration(
                serviceType: pluginType,
                title: "Non Built-in",
                apiKeyRequirement: .none,
                isStream: false,
                allowsMultipleInstances: false,
                makeService: {
                    PluginQueryService(definition: PluginDefinition(
                        id: "com.example.nonbuiltin",
                        displayName: "X",
                        script: ""
                    ))
                }
            )
        )
        defer { QueryServiceFactory.shared.unregisterDynamicService(serviceType: pluginType) }
        #expect(QueryServiceFactory.shared.builtInService(matchingPublicID: pluginType.rawValue) == nil)
    }

    @Test("vocabulary.add accepts phonetics string and ResultRowState classifies CJK sentences and paragraphs")
    func testVocabularyStringPhoneticsAndQueryTypeClassification() async throws {
        let added = ContractLockedBox<[PluginVocabularyAddPayload]>([])
        let capabilities = PluginHostCapabilities(
            hooks: PluginHostCapabilityHooks(
                vocabularyAdder: { payload in
                    added.withValue { $0.append(payload) }
                }
            )
        )
        let runtime = PluginRuntimeManager(hostCapabilities: capabilities)
        let script = """
        async function translate() {
            await easydict.vocabulary.add({
                word: 'serendipity',
                translation: '意外发现',
                phonetics: '/ˌser.ənˈdɪp.ə.ti/',
                notes: 'great word',
                sourceLanguage: 'en',
                targetLanguage: 'zh-Hans',
            });
            return { text: 'ok' };
        }
        """
        let req = PluginExecutionRequest(
            pluginID: "test.vocabstring",
            script: script,
            query: PluginTranslateQuery(text: "serendipity", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        _ = try await runtime.execute(
            req,
            networkPolicy: PluginNetworkPolicy(),
            permissions: PluginPermissions(vocabulary: ["add"])
        )
        let entries = added.withValue { $0 }
        #expect(entries.count == 1)
        #expect(entries[0].phonetic == "/ˌser.ənˈdɪp.ə.ti/")

        await MainActor.run {
            #expect(ResultRowState.classifyQueryType(text: "apple") == "word")
            #expect(ResultRowState.classifyQueryType(text: "苹果") == "word")
            #expect(ResultRowState.classifyQueryType(text: "今天天气真不错") == "sentence")
            #expect(ResultRowState.classifyQueryType(text: "Hello world") == "sentence")
            #expect(ResultRowState.classifyQueryType(text: "First line\nSecond line") == "paragraph")
        }
    }

    @Test("services.translate rejects blank serviceId and action when.queryType 'text' matches any non-empty query")
    func testBlankServiceIdRejectedAndActionTextWildcardMatchesNonEmptyQueries() async throws {
        let runtime = PluginRuntimeManager()
        do {
            _ = try await runtime.execute(
                PluginExecutionRequest(
                    pluginID: "com.example.blank-service",
                    script: """
                    async function translate(q) {
                        return await easydict.services.translate({ serviceId: '   ', text: q.text });
                    }
                    """,
                    query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans")
                ),
                networkPolicy: PluginNetworkPolicy(),
                permissions: PluginPermissions(services: ["google"], allowAllBuiltInServices: true)
            )
            Issue.record("Expected invalidRequest error for blank serviceId")
        } catch let error as PluginError {
            #expect(error.message.contains("serviceId"))
        }

        let textAction = PluginActionDefinition(
            id: "any-text",
            title: "Any Text",
            handler: "copyMarkdown",
            contexts: [.result],
            when: PluginActionWhen(hasResult: true, queryType: ["text"])
        )
        let wordContext = PluginActionContext(
            query: PluginTranslateQuery(text: "apple", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "苹果", detectedLanguage: "en"),
            queryType: "word"
        )
        let sentenceContext = PluginActionContext(
            query: PluginTranslateQuery(text: "hello world", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "你好世界", detectedLanguage: "en"),
            queryType: "sentence"
        )
        let blankTextContext = PluginActionContext(
            query: PluginTranslateQuery(text: "   ", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: " ", detectedLanguage: "en")
        )
        #expect(PluginActionDispatcher.matches(textAction, context: wordContext) == true)
        #expect(PluginActionDispatcher.matches(textAction, context: sentenceContext) == true)
        #expect(PluginActionDispatcher.matches(textAction, context: blankTextContext) == false)
    }
}

// MARK: - ContractLockedBox

private final class ContractLockedBox<Value>: @unchecked Sendable {
    // MARK: Lifecycle

    init(_ initialValue: Value) {
        self.storage = initialValue
    }

    // MARK: Internal

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&storage) }
    }

    // MARK: Private

    private let lock = NSLock()
    private var storage: Value
}

// MARK: - DirectStreamStubTransport

private final class DirectStreamStubTransport: PluginHTTPTransport, @unchecked Sendable {
    // MARK: Lifecycle

    init(chunks: [String]) {
        self.chunks = chunks
    }

    // MARK: Internal

    func send(
        _ request: URLRequest,
        policy: PluginNetworkPolicy,
        maxResponseBytes: Int
    ) async throws
        -> PluginHTTPResponse {
        PluginHTTPResponse(
            status: 200,
            statusText: "OK",
            url: request.url?.absoluteString ?? "",
            headers: [:],
            bodyBase64: ""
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
        let meta = PluginHTTPStreamMetadata(
            status: 200,
            statusText: "OK",
            url: request.url?.absoluteString ?? "",
            headers: ["content-type": "text/event-stream"]
        )
        onHeaders(meta)
        for chunk in chunks {
            onChunk(Data(chunk.utf8))
        }
        return meta
    }

    // MARK: Private

    private let chunks: [String]
}
