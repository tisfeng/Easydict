//
//  PluginCoreIntegrationTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Foundation
import Testing

// MARK: - DeterministicPluginTransport

private final class DeterministicPluginTransport: PluginHTTPTransport, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        handler: @escaping @Sendable (URLRequest, PluginNetworkPolicy, Int) async throws -> PluginHTTPResponse
    ) {
        self.handler = handler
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
        return try await handler(request, policy, maxResponseBytes)
    }

    // MARK: Private

    private let handler: @Sendable (URLRequest, PluginNetworkPolicy, Int) async throws -> PluginHTTPResponse
    private let lock = NSLock()
    private var requests: [URLRequest] = []
}

// MARK: - PluginCoreIntegrationTests

@Suite("Plugin Core Lifecycle, Permissions, Mapping, Icons, ServiceStore & Real Examples", .serialized)
struct PluginCoreIntegrationTests {
    // MARK: Internal

    @Test(
        "PluginManager enforces enabled state, PluginInvocationSource boundaries, and global kill switch"
    )
    func testAuthorizationMatrixAndKillSwitch() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let archive = try env.makeArchive(
            pluginID: "com.example.auth",
            version: "1.0.0",
            script: "async function translate(q) { return { text: q.text }; }"
        )
        let record = try env.manager.installArchive(at: archive)
        #expect(record.enabled == false)

        // Newly installed plugin is disabled for all invocation sources.
        #expect(env.manager
            .canExecute(pluginID: record.id, source: .manualQuery) == .failure(.pluginDisabled(pluginID: record.id)))
        #expect(env.manager
            .canExecute(pluginID: record.id, source: .automaticQuery) == .failure(.pluginDisabled(pluginID: record.id)))

        // Enable plugin -> in-app window queries allowed; externalAPI/cli/textReplacement blocked.
        try env.manager.setEnabled(true, pluginID: record.id)
        #expect((try? env.manager.canExecute(pluginID: record.id, source: .manualQuery).get())?.id == record.id)
        #expect((try? env.manager.canExecute(pluginID: record.id, source: .automaticQuery).get())?.id == record.id)
        #expect((try? env.manager.canExecute(pluginID: record.id, source: .settingsValidation).get())?.id == record.id)
        #expect(
            env.manager.canExecute(pluginID: record.id, source: .externalAPI)
                == .failure(.unauthorizedInvocationSource(pluginID: record.id, source: .externalAPI))
        )
        #expect(
            env.manager.canExecute(pluginID: record.id, source: .cli)
                == .failure(.unauthorizedInvocationSource(pluginID: record.id, source: .cli))
        )
        #expect(
            env.manager.canExecute(pluginID: record.id, source: .textReplacement)
                == .failure(.unauthorizedInvocationSource(pluginID: record.id, source: .textReplacement))
        )

        // Global kill switch blocks everything immediately.
        try env.manager.setDisableAllPlugins(true)
        #expect(env.manager.canExecute(pluginID: record.id, source: .manualQuery) == .failure(.allPluginsDisabled))
        #expect(env.manager.canExecute(pluginID: record.id, source: .automaticQuery) == .failure(.allPluginsDisabled))
    }

    @Test("PluginOptionsStore rejects secret options and PluginLogger redacts secrets")
    func testOptionsStoreAndRedactedLogging() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let examplesRoot = try TestPluginEnvironment.examplesRootURL()
        let customTranslatorDir = examplesRoot.appendingPathComponent("custom-translator", isDirectory: true)
        let record = try env.manager.loadDevelopmentFolder(at: customTranslatorDir)

        // Non-secret options resolve defaults and persist cleanly.
        let defaults = env.manager.options(for: record.id)
        #expect(defaults["tone"] == .string("neutral"))
        #expect(defaults["preserveFormatting"] == .bool(true))

        try env.manager.setOption(.string("formal"), key: "tone", pluginID: record.id)
        #expect(env.manager.options(for: record.id)["tone"] == .string("formal"))

        // Secret option must NEVER be accepted by PluginOptionsStore.
        #expect(throws: PluginOptionsStoreError.secretOptionForbidden(key: "apiKey")) {
            try env.manager.setOption(.string("sk-live-secret"), key: "apiKey", pluginID: record.id)
        }

        // Store secret in secretStore and verify redacted logging strips both the secret and Bearer tokens.
        try env.manager.setSecret("sk-super-secret-999", key: "apiKey", pluginID: record.id)
        env.manager.writeRedactedLog(
            level: "warn",
            pluginID: record.id,
            message: "Failed with sk-super-secret-999 and Authorization: Bearer tok_1234567890"
        )
        let logContent = try String(contentsOf: env.pathManager.pluginLogFileURL(for: record.id), encoding: .utf8)
        #expect(!logContent.contains("sk-super-secret-999"))
        #expect(!logContent.contains("tok_1234567890"))
        #expect(logContent.contains("[REDACTED]"))
    }

    @Test(
        "PluginResultMapper maps Phase 1 structured dictionary into native DictionaryEntry while preserving plain text"
    )
    func testPluginResultMapperStructuredDictionary() throws {
        let pluginResult = PluginTranslateResult(
            text: "a greeting",
            detectedLanguage: "en",
            dictionary: PluginDictionaryResult(
                word: "hello",
                phonetics: [
                    PluginWordPhonetic(text: "/həˈloʊ/", audioUrl: "https://example.com/hello.mp3", accent: "US"),
                ],
                definitions: [
                    PluginWordDefinition(
                        partOfSpeech: "noun",
                        meanings: ["an expression of greeting"],
                        examples: ["She gave a warm hello."]
                    ),
                ],
                forms: [
                    PluginWordForm(name: "plural", value: "hellos"),
                    PluginWordForm(name: "plural", value: "helloes"),
                ],
                synonyms: ["hi", "greetings"],
                antonyms: ["goodbye"]
            )
        )

        let queryResult = PluginResultMapper.apply(
            pluginResult,
            queryText: "hello",
            from: .auto,
            to: .simplifiedChinese
        )

        #expect(queryResult.translatedResults == ["a greeting"])
        #expect(queryResult.translatedText == "a greeting")
        #expect(queryResult.from == .english)

        let entry = try #require(queryResult.dictionaryEntry)
        #expect(entry.phonetics?.count == 1)
        #expect(entry.phonetics?.first?.word == "hello")
        #expect(entry.phonetics?.first?.value == "həˈloʊ")
        #expect(entry.phonetics?.first?.speakURL == "https://example.com/hello.mp3")
        #expect(entry.phonetics?.first?.accent == "US")

        #expect(entry.parts?.count == 1)
        #expect(entry.parts?.first?.part == "n.")
        #expect(entry.parts?.first?.means == ["an expression of greeting"])

        #expect(entry.exchanges?.count == 1)
        #expect(entry.exchanges?.first?.name == "plural")
        #expect(entry.exchanges?.first?.words == ["hellos", "helloes"])

        #expect(entry.synonyms?.first?.means == ["hi", "greetings"])
        #expect(entry.antonyms?.first?.means == ["goodbye"])
    }

    @Test("ServiceIcon loads valid PNG, enforces dimension/format limits, and falls back to SF Symbol")
    func testServiceIconPNGValidationAndFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-icon-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a valid 32x32 PNG.
        let validPNGURL = tempDir.appendingPathComponent("valid.png")
        try Self.makePNGData(width: 32, height: 32).write(to: validPNGURL)
        let dims = try PluginIconValidator.validatePNG(at: validPNGURL)
        #expect(dims.width == 32 && dims.height == 32)

        let resolvedValid = ServiceIcon.plugin(validPNGURL).resolveNSImage(maxPixelSize: 32)
        #expect(resolvedValid.size.width > 0)

        // Create an oversized 600x600 PNG -> validator rejects, ServiceIcon falls back cleanly.
        let oversizedPNGURL = tempDir.appendingPathComponent("oversized.png")
        try Self.makePNGData(width: 600, height: 600).write(to: oversizedPNGURL)
        #expect(throws: PluginIconValidationError.dimensionsOutOfBounds(width: 600, height: 600, maxDimension: 512)) {
            try PluginIconValidator.validatePNG(at: oversizedPNGURL)
        }

        // Invalid bytes -> validator rejects, ServiceIcon falls back to SF Symbol.
        let corruptURL = tempDir.appendingPathComponent("corrupt.png")
        try Data("not a png".utf8).write(to: corruptURL)
        #expect(throws: PluginIconValidationError.invalidPNGFormat) {
            try PluginIconValidator.validatePNG(at: corruptURL)
        }
        let fallbackImage = ServiceIcon.plugin(corruptURL).resolveNSImage()
        #expect(fallbackImage.size.width > 0)
    }

    @Test("ServiceStore defaults plugin services to disabled on addition and handles missing plugins without asserting")
    @MainActor
    func testServiceStorePluginDefaultDisabledAndMissingResilience() throws {
        let suiteName = "com.izual.Easydict.plugin.servicestore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let factory = QueryServiceFactory()
        let env = try TestPluginEnvironment(serviceFactory: factory)
        defer { env.cleanup() }

        let store = ServiceStore(userDefaults: defaults, serviceFactory: factory)

        // Missing plugin ID must return nil gracefully without crashing or triggering assertionFailure.
        #expect(store.service("plugin.com.example.missing", windowType: .main) == nil)

        // Install a plugin so it registers dynamically into `factory`.
        let archive = try env.makeArchive(
            pluginID: "com.example.storetest",
            version: "1.0.0",
            script: "async function translate(q) { return { text: q.text }; }"
        )
        let record = try env.manager.installArchive(at: archive)

        let added = store.addServiceType(record.serviceType.rawValue, windowType: .main)
        #expect(added == true)

        // Newly added plugin service must default to disabled in ServiceStore.
        let info = try #require(store.serviceInfo(withType: record.serviceType, serviceId: "", windowType: .main))
        #expect(info.enabled == false)

        // Uninstall plugin -> saved window order still contains the ID, and `store.service` returns nil cleanly.
        try env.manager.uninstallPlugin(pluginID: record.id)
        #expect(store.allServiceTypes(.main).contains(record.serviceType.rawValue))
        #expect(store.service(record.serviceType.rawValue, windowType: .main) == nil)
    }

    @Test("End-to-end execution of real example plugins: uppercase, dictionary, and custom-translator")
    func testRealExamplePluginsEndToEnd() async throws {
        let transport = DeterministicPluginTransport { request, _, _ in
            let urlString = request.url?.absoluteString ?? ""
            if urlString.contains("api.dictionaryapi.dev") {
                let json = """
                [{
                  "word": "hello",
                  "phonetics": [{ "text": "/həˈloʊ/", "audio": "https://api.dictionaryapi.dev/media/hello.mp3" }],
                  "meanings": [{
                    "partOfSpeech": "noun",
                    "definitions": [{ "definition": "a greeting", "example": "say hello" }]
                  }]
                }]
                """
                return PluginHTTPResponse(
                    status: 200,
                    statusText: "OK",
                    url: urlString,
                    headers: ["content-type": "application/json"],
                    bodyBase64: Data(json.utf8).base64EncodedString()
                )
            }
            if urlString == "https://api.example.com/v1/translate" {
                let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let replyJSON = try JSONSerialization.data(withJSONObject: [
                    "translatedText": "auth=\(authHeader)|body=\(bodyText)",
                    "detectedLanguage": "en",
                ])
                return PluginHTTPResponse(
                    status: 200,
                    statusText: "OK",
                    url: urlString,
                    headers: ["content-type": "application/json"],
                    bodyBase64: replyJSON.base64EncodedString()
                )
            }
            throw PluginError(code: .httpFailed, message: "Unexpected URL: \(urlString)")
        }

        let secretStore = InMemoryPluginSecretStore()
        let httpClient = PluginHTTPClient(secretStore: secretStore, transport: transport)
        let runtime = PluginRuntimeManager(httpClient: httpClient, secretStore: secretStore)
        let factory = QueryServiceFactory()
        let env = try TestPluginEnvironment(runtime: runtime, serviceFactory: factory)
        defer { env.cleanup() }

        let examplesRoot = try TestPluginEnvironment.examplesRootURL()

        // 1. Real `uppercase` example plugin
        let uppercaseRecord = try env.manager.loadDevelopmentFolder(
            at: examplesRoot.appendingPathComponent("uppercase", isDirectory: true)
        )
        try env.manager.setEnabled(true, pluginID: uppercaseRecord.id)
        let uppercaseService = try #require(
            factory.service(withTypeId: uppercaseRecord.serviceType.rawValue) as? PluginQueryService
        )
        let uppercaseResult = try await uppercaseService.translate(
            "  hello easydict  ",
            from: .english,
            to: .simplifiedChinese,
            source: .manualQuery
        )
        #expect(uppercaseResult.translatedText == "HELLO EASYDICT")

        // 2. Real `dictionary` example plugin
        let dictRecord = try env.manager.loadDevelopmentFolder(
            at: examplesRoot.appendingPathComponent("dictionary", isDirectory: true)
        )
        try env.manager.setEnabled(true, pluginID: dictRecord.id)
        let dictService = try #require(
            factory.service(withTypeId: dictRecord.serviceType.rawValue) as? PluginQueryService
        )
        #expect(dictService.intelligentQueryTextType() == .dictionary)
        #expect(!dictService.hasPrivateAPIKey())
        let audioPolicy = try dictService.pronunciationPolicy()
        let audioRedirect = RedirectPolicyDelegate(policy: audioPolicy, originalOrigin: nil)
        let insecure = try #require(URL(string: "http://example.com/hello.mp3"))
        #expect(throws: PluginError.self) {
            try audioRedirect.sanitizedRedirectRequest(for: URLRequest(url: insecure))
        }
        let dictResult = try await dictService.translate(
            "hello",
            from: .english,
            to: .english,
            source: .manualQuery
        )
        #expect(dictResult.translatedText == "a greeting")
        #expect(dictResult.dictionaryEntry?.phonetics?.first?.value == "həˈloʊ")
        #expect(dictResult.dictionaryEntry?.parts?.first?.part == "n.")
        #expect(dictResult.dictionaryEntry?.parts?.first?.means == ["a greeting"])
        try env.manager.setEnabled(false, pluginID: dictRecord.id)
        #expect(throws: PluginAuthorizationError.self) { try dictService.pronunciationPolicy() }

        // 3. Real `custom-translator` example plugin (Keychain secret Bearer injection + options)
        let customRecord = try env.manager.loadDevelopmentFolder(
            at: examplesRoot.appendingPathComponent("custom-translator", isDirectory: true)
        )
        try env.manager.setEnabled(true, pluginID: customRecord.id)
        try env.manager.setOption(.string("formal"), key: "tone", pluginID: customRecord.id)
        try secretStore.setSecret("sk-real-key-42", pluginID: customRecord.id, key: "apiKey")

        let customService = try #require(
            factory.service(withTypeId: customRecord.serviceType.rawValue) as? PluginQueryService
        )
        #expect(customService.intelligentQueryTextType() == [.translation, .sentence])
        #expect(!customService.hasPrivateAPIKey())
        try env.manager.setSecret("configured", key: "apiKey", pluginID: customRecord.id)
        #expect(customService.hasPrivateAPIKey())
        let customResult = try await customService.translate(
            "Good morning",
            from: .english,
            to: .simplifiedChinese,
            source: .manualQuery
        )
        let translated = try #require(customResult.translatedText)
        #expect(translated.contains("auth=Bearer sk-real-key-42"))
        #expect(translated.contains("\"tone\":\"formal\""))
        #expect(translated.contains("\"preserveFormatting\":true"))
    }

    @Test("Runtime JS logs redact Keychain secrets while signing without algorithm declarations")
    func testRuntimeLogRedactionAndSigning() async throws {
        let factory = QueryServiceFactory()
        let env = try TestPluginEnvironment(serviceFactory: factory)
        defer { env.cleanup() }

        let manifest = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.sec-runtime",
          "name": "Security Runtime Test",
          "version": "1.0.0",
          "main": "main.js",
          "services": [{ "id": "sec-runtime", "name": "Security Runtime", "capabilities": ["translate"] }],
          "options": [{ "key": "apiSecret", "type": "secret", "title": "API Secret" }]
        }
        """
        let script = """
        async function translate(query) {
            console.log('leaked secret:', 'raw-non-bearer-secret-777');
            easydict.log.warn('logged secret', { value: 'raw-non-bearer-secret-777' });
            const allowedSig = await easydict.crypto.hmacSha256({ secretRef: 'apiSecret' }, query.text, 'hex');
            return { text: allowedSig };
        }
        """
        let archive = try env.makeRawZip(entries: [
            ("manifest.json", Data(manifest.utf8)),
            ("main.js", Data(script.utf8)),
        ])

        let record = try env.manager.installArchive(at: archive)
        try env.manager.setEnabled(true, pluginID: record.id)
        try env.manager.setSecret("raw-non-bearer-secret-777", key: "apiSecret", pluginID: record.id)

        let service = try #require(factory.service(withTypeId: record.serviceType.rawValue) as? PluginQueryService)
        let result = try await service.translate("payload", from: .english, to: .english, source: .manualQuery)
        let output = try #require(result.translatedText)
        #expect(output.count == 64)

        let logContent = try String(contentsOf: env.pathManager.pluginLogFileURL(for: record.id), encoding: .utf8)
        #expect(!logContent.contains("raw-non-bearer-secret-777"))
        #expect(logContent.contains("[REDACTED]"))
    }

    // MARK: Private

    private static func makePNGData(width: Int, height: Int) throws -> Data {
        guard let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: width,
                  pixelsHigh: height,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ),
              let data = rep.representation(using: .png, properties: [:])
        else {
            throw PluginIconValidationError.invalidPNGFormat
        }
        return data
    }
}

extension PluginCoreIntegrationTests {
    @Test("Query credential stripping, redirect auth header stripping, Set-Cookie removal, and alternate IP blocking")
    func testHTTPAndNetworkPolicyHardening() async throws {
        let secretStore = InMemoryPluginSecretStore()
        try secretStore.setSecret("top-secret-key-42", pluginID: "test.leak", key: "apiKey")

        let transport = DeterministicPluginTransport { request, _, _ in
            PluginHTTPResponse(
                status: 200,
                statusText: "OK",
                url: request.url?.absoluteString ?? "",
                headers: [
                    "content-type": "application/json",
                    "Set-Cookie": "session=secret-cookie",
                    "set-cookie": "session2=secret-cookie2",
                ],
                bodyBase64: Data("{\"ok\":true}".utf8).base64EncodedString()
            )
        }
        let client = PluginHTTPClient(secretStore: secretStore, transport: transport)
        let policy = PluginNetworkPolicy(allowsNetwork: true)
        let request = PluginHTTPRequest(
            pluginID: "test.leak",
            url: "https://api.example.com/v1/translate?lang=en",
            method: "GET",
            auth: PluginFetchAuth(type: "query", secret: "apiKey", name: "key")
        )

        let response = try await client.perform(request, policy: policy)
        #expect(!response.url.contains("top-secret-key-42"))
        #expect(!response.url.contains("key="))
        #expect(response.url.contains("lang=en"))
        #expect(response.headers["set-cookie"] == nil)
        #expect(response.headers["Set-Cookie"] == nil)

        let streamMeta = try await client.performStream(request, policy: policy, onHeaders: { _ in }, onChunk: { _ in })
        #expect(!streamMeta.url.contains("top-secret-key-42"))
        #expect(streamMeta.headers["set-cookie"] == nil)

        let redirectPolicy = PluginNetworkPolicy(allowsNetwork: true)
        let delegate = RedirectPolicyDelegate(
            policy: redirectPolicy,
            originalOrigin: "https://origin-a.example.com",
            sensitiveHeaders: ["X-API-Key", "X-Custom-Token"]
        )
        var crossReq = URLRequest(url: try #require(URL(string: "https://origin-b.example.com/target")))
        crossReq.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        crossReq.setValue("secret-1", forHTTPHeaderField: "X-API-Key")
        crossReq.setValue("secret-2", forHTTPHeaderField: "x-custom-token")
        crossReq.setValue("keep-me", forHTTPHeaderField: "X-Trace-ID")
        let sanitizedCross = try delegate.sanitizedRedirectRequest(for: crossReq)
        #expect(sanitizedCross.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(sanitizedCross.value(forHTTPHeaderField: "X-API-Key") == nil)
        #expect(sanitizedCross.value(forHTTPHeaderField: "x-custom-token") == nil)
        #expect(sanitizedCross.value(forHTTPHeaderField: "X-Trace-ID") == "keep-me")

        #expect(PluginNetworkPolicy.isNonCanonicalIPHost("2130706433"))
        #expect(PluginNetworkPolicy.isNonCanonicalIPHost("0x7f000001"))
        #expect(PluginNetworkPolicy.isNonCanonicalIPHost("127.1"))
        #expect(PluginNetworkPolicy.isNonCanonicalIPHost("0177.0.0.1"))
        #expect(PluginNetworkPolicy.isLoopbackHost("localhost."))
        #expect(PluginNetworkPolicy.isLoopbackHost("::"))
        #expect(PluginNetworkPolicy.isLoopbackHost("0:0:0:0:0:0:0:1"))
        #expect(PluginNetworkPolicy.isLoopbackHost("::ffff:127.0.0.1"))
        #expect(PluginNetworkPolicy.isLoopbackHost("::ffff:0.0.0.0"))

        let vaporPolicy = PluginNetworkPolicy(allowsNetwork: true, blockedLocalPorts: [8080])
        for raw in [
            "http://localhost.:8080/translate",
            "http://2130706433:8080/translate",
            "http://0x7f000001:8080/translate",
            "http://127.1:8080/translate",
            "http://0177.0.0.1:8080/translate",
            "http://[::]:8080/translate",
            "http://[0:0:0:0:0:0:0:1]:8080/translate",
            "http://[::ffff:127.0.0.1]:8080/translate",
            "http://[::ffff:0.0.0.0]:8080/translate",
        ] {
            let url = try #require(URL(string: raw))
            #expect(throws: PluginError.self) { try vaporPolicy.validate(url: url, method: "POST") }
        }
        // Offline policy rejects all outbound HTTP requests.
        let offlinePolicy = PluginNetworkPolicy(allowsNetwork: false)
        #expect(throws: PluginError.self) {
            try offlinePolicy.validate(url: try #require(URL(string: "https://api.example.com/v1")), method: "GET")
        }
        // Exercise the resolver independently of the URL's literal-host check.
        #expect(throws: PluginError.self) {
            try vaporPolicy.validateResolvedDestination(
                for: try #require(URL(string: "http://localhost:8080/selectedText"))
            )
        }
    }

    @Test("Structured crypto input, streaming 401 rejection, console.info, and 60s timeout")
    func testStructuredCryptoStreamingErrorsAndConsoleInfo() async throws {
        #expect(URLSessionPluginHTTPTransport.makeEphemeralConfiguration().timeoutIntervalForResource == 60)

        let secretStore = InMemoryPluginSecretStore()
        try secretStore.setSecret("s3cr3t", pluginID: "test.crypto", key: "apiSecret")
        let errorTransport = DeterministicPluginTransport { request, _, _ in
            PluginHTTPResponse(
                status: 401,
                statusText: "Unauthorized",
                url: request.url?.absoluteString ?? "",
                headers: [:],
                bodyBase64: Data("unauthorized".utf8).base64EncodedString()
            )
        }
        let runtime = PluginRuntimeManager(
            httpClient: PluginHTTPClient(secretStore: secretStore, transport: errorTransport),
            secretStore: secretStore
        )
        let policy = PluginNetworkPolicy(allowsNetwork: true)

        let script = """
        async function translate(query) {
            console.info('crypto check started');
            const md5Composite = await easydict.crypto.md5(['app', query.text, { secretRef: 'apiSecret' }]);
            const sha256Ref = await easydict.crypto.sha256({ secretRef: 'apiSecret' });
            const hmacRef = await easydict.crypto.hmacSha256({ secretRef: 'apiSecret' }, ['pre:', { secretRef: 'apiSecret' }]);
            let badInputThrew = false;
            try { await easydict.crypto.md5({ notASecretRef: true }); } catch (e) { badInputThrew = e instanceof TypeError; }
            let directErr = '';
            try {
                for await (const _c of easydict.http.stream('https://api.example.com/stream')) {}
            } catch (e) {
                directErr = String(e.message || e);
            }
            let awaitErr = '';
            try { await easydict.http.stream('https://api.example.com/stream'); } catch (e) { awaitErr = String(e.message || e); }
            return { text: JSON.stringify({ md5Composite, sha256Ref, hmacRef, badInputThrew, directErr, awaitErr }) };
        }
        """
        let req = PluginExecutionRequest(
            pluginID: "test.crypto",
            script: script,
            query: PluginTranslateQuery(text: "hello", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        let res = try await runtime.execute(req, networkPolicy: policy)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(res.text.utf8)) as? [String: Any])
        #expect(json["badInputThrew"] as? Bool == true)
        #expect((json["directErr"] as? String)?.contains("401") == true)
        #expect((json["awaitErr"] as? String)?.contains("401") == true)

        let expectedMD5 = try PluginCryptoHelper.compute(
            PluginCryptoRequest(
                pluginID: "test.crypto",
                algorithm: "md5",
                dataBase64: Data("apphellos3cr3t".utf8).base64EncodedString()
            ),
            credentialStore: PluginCredentialStore()
        ).digest
        #expect(json["md5Composite"] as? String == expectedMD5)
    }

    @Test(
        "Plugin calls a fresh built-in translator through the host",
        .tags(.requiresLocalEnvironment),
        arguments: ["google", "apple"]
    )
    func testBuiltInTranslation(serviceID: String) async throws {
        let request = PluginExecutionRequest(
            pluginID: "com.example.builtin",
            script: """
            async function translate(query) {
              return await easydict.services.translate(query.text, { serviceId: "\(serviceID)", from: "auto", to: "zh-Hans" });
            }
            """,
            query: PluginTranslateQuery(text: "Good morning", from: "auto", to: "zh-Hans")
        )
        let result = try await PluginRuntimeManager().execute(
            request, networkPolicy: PluginNetworkPolicy(), permissions: PluginPermissions(services: true)
        )
        #expect(!result.text.isEmpty)
        #expect(result.text != "Good morning")
    }

    @Test("Runtime enforcement strips built-in services permission whenever approvedBuiltInServices is false")
    func testApprovedBuiltInServicesRuntimeEnforcement() async throws {
        let called = NSLock()
        nonisolated(unsafe) var serviceCallCount = 0
        let hooks = PluginHostCapabilityHooks(
            serviceTranslator: { _, text, _, _ in
                called.withLock { serviceCallCount += 1 }
                return ("translated:\(text)", "en")
            }
        )
        let hostCapabilities = PluginHostCapabilities(hooks: hooks)
        let runtime = PluginRuntimeManager(hostCapabilities: hostCapabilities)
        let factory = QueryServiceFactory()
        let env = try TestPluginEnvironment(runtime: runtime, serviceFactory: factory)
        defer { env.cleanup() }

        let devDir = env.root.appendingPathComponent("unapproved-svc", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.unapproved-svc",
          "name": "Unapproved Service Caller",
          "version": "1.0.0",
          "main": "main.js",
          "permissions": {
            "services": true
          },
          "services": [{ "id": "svc", "name": "Svc", "capabilities": ["translate"] }],
          "actions": [{ "id": "act", "title": "Act", "handler": "runAction", "contexts": ["result"] }]
        }
        """
        let scriptJS = """
        async function translate(query) {
            const res = await easydict.services.translate({ serviceId: 'google', text: query.text, to: 'zh-Hans' });
            return { text: res.text };
        }
        async function runAction(ctx) {
            const res = await easydict.services.translate({ serviceId: 'google', text: ctx.query.text, to: 'zh-Hans' });
            return { message: res.text };
        }
        """
        try Data(manifestJSON.utf8).write(to: devDir.appendingPathComponent("manifest.json"))
        try Data(scriptJS.utf8).write(to: devDir.appendingPathComponent("main.js"))

        // Persist a record with permissions.services == true in manifest but approvedBuiltInServices == false.
        let manifest = try PluginManifestValidator.decodeAndValidate(from: Data(manifestJSON.utf8))
        let unapprovedRecord = PluginRecord(
            manifest: manifest,
            sourceKind: .developmentFolder(path: devDir.path),
            enabled: true,
            approvedBuiltInServices: false
        )
        let registry = PluginRegistry(pathManager: env.pathManager)
        try registry.save(PluginRegistrySnapshot(plugins: [unapprovedRecord]))
        env.manager.loadInstalledPlugins()

        let loaded = try #require(env.manager.plugin(id: unapprovedRecord.id))
        let effective = env.manager.effectivePermissions(for: loaded)
        #expect(effective.services == nil)
        #expect(effective.legacyServices == nil)

        // 1. PluginQueryService must fail at runtime without invoking built-in serviceTranslator.
        let service = try #require(factory.service(withTypeId: loaded.serviceType.rawValue) as? PluginQueryService)
        await #expect(throws: Error.self) {
            _ = try await service.translate("hello", from: .english, to: .simplifiedChinese, source: .manualQuery)
        }

        // 2. PluginActionDispatcher must also fail at runtime without invoking built-in serviceTranslator.
        let dispatcher = PluginActionDispatcher(pluginManager: env.manager)
        let actionContext = PluginActionContext(
            query: PluginTranslateQuery(text: "hello", from: "en", to: "zh-Hans"),
            result: PluginActionResultSnapshot(text: "你好")
        )
        do {
            _ = try await dispatcher.execute(pluginID: loaded.id, actionID: "act", context: actionContext)
            Issue.record("Expected unauthorized error when approvedBuiltInServices is false")
        } catch let error as PluginError {
            #expect(error.message.contains("not permitted"))
        }

        #expect(called.withLock { serviceCallCount } == 0)
    }

    @Test("Cancelling an active plugin request invokes real JS query.signal abort listener")
    func testRealJSAbortSignalListenerOnCancel() async throws {
        let logLock = NSLock()
        nonisolated(unsafe) var capturedLogs: [String] = []
        let runtime = PluginRuntimeManager(logHandler: { _, _, message in
            logLock.withLock { capturedLogs.append(message) }
        })

        // Cancelling an unknown requestID is a safe no-op.
        runtime.cancel(requestID: "non-existent-\(UUID().uuidString)")

        let abortReqID = UUID().uuidString
        let abortTask = Task {
            try await runtime.execute(
                PluginExecutionRequest(
                    requestID: abortReqID,
                    pluginID: "test.abortsignal",
                    script: """
                    async function translate(query) {
                        query.signal.addEventListener('abort', () => {
                            easydict.log.info('js-abort-listener-fired:' + query.signal.aborted);
                        });
                        easydict.log.info('js-abort-listener-ready');
                        await new Promise(() => {});
                    }
                    """,
                    query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans"),
                    timeoutSeconds: 10
                ),
                networkPolicy: PluginNetworkPolicy()
            )
        }

        // Wait until JS has registered the abort listener before cancelling.
        var abortListenerReady = false
        for _ in 0 ..< 100 {
            if logLock.withLock({ capturedLogs.contains("js-abort-listener-ready") }) {
                abortListenerReady = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(abortListenerReady == true)

        runtime.cancel(requestID: abortReqID)
        await #expect(throws: CancellationError.self) {
            _ = try await abortTask.value
        }

        // Wait briefly for the serial JS queue to flush the abort listener log back over XPC.
        var abortListenerFired = false
        for _ in 0 ..< 40 {
            if logLock.withLock({ capturedLogs.contains("js-abort-listener-fired:true") }) {
                abortListenerFired = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(abortListenerFired == true)
    }

    @Test("Cancel grace watchdog, logger safety, and collateral restart handling")
    func testCancelGraceWatchdogAndCollateralRestart() async throws {
        #expect(!PluginLogger.isSafePluginID("../escape"))
        #expect(!PluginLogger.isSafePluginID("a/b"))
        #expect(PluginLogger.isSafePluginID("com.example.plugin"))

        let runtime = PluginRuntimeManager()

        // 1. Cancelling a sync infinite loop resumes immediately and grace watchdog kills & recovers Runner.
        let pidBefore = try await runtime.currentRunnerPID()
        let spinReqID = UUID().uuidString
        let spinTask = Task {
            try await runtime.execute(
                PluginExecutionRequest(
                    requestID: spinReqID,
                    pluginID: "test.spin",
                    script: "function translate() { while (true) {} }",
                    query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans"),
                    timeoutSeconds: 10
                ),
                networkPolicy: PluginNetworkPolicy()
            )
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        runtime.cancel(requestID: spinReqID)
        await #expect(throws: CancellationError.self) {
            _ = try await spinTask.value
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let pidAfter = try await runtime.currentRunnerPID()
        #expect(pidAfter != pidBefore)

        // 3. Concurrent request fails cleanly with .collateralRunnerRestart (not .timeout) and next query succeeds on fresh Runner.
        let goodRequest = PluginExecutionRequest(
            pluginID: "test.good",
            script: """
            async function translate(query) {
                await new Promise((r) => setTimeout(r, 600));
                return { text: 'ok:' + query.text };
            }
            """,
            query: PluginTranslateQuery(text: "hello", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        let badRequest = PluginExecutionRequest(
            pluginID: "test.bad",
            script: "function translate() { while (true) {} }",
            query: PluginTranslateQuery(text: "boom", from: "en", to: "zh-Hans"),
            timeoutSeconds: 0.25
        )

        async let goodTask: Result<PluginTranslateResult, Error> = {
            do {
                return try await .success(runtime.execute(goodRequest, networkPolicy: PluginNetworkPolicy()))
            } catch {
                return .failure(error)
            }
        }()
        try await Task.sleep(nanoseconds: 50_000_000)
        do {
            _ = try await runtime.execute(badRequest, networkPolicy: PluginNetworkPolicy())
            Issue.record("Expected timeout on wedged plugin")
        } catch let error as PluginError {
            #expect(error.code == .timeout)
        }

        let goodOutcome = await goodTask
        switch goodOutcome {
        case .success:
            Issue.record("Expected concurrent request to fail with .collateralRunnerRestart instead of auto-retrying")
        case let .failure(error):
            let pluginError = try #require(error as? PluginError)
            #expect(pluginError.code == .collateralRunnerRestart)
            #expect(pluginError.code != .timeout)
        }

        // Next query via PluginQueryService succeeds cleanly on the fresh Runner.
        let goodService = PluginQueryService(
            definition: PluginDefinition(
                id: "test.good",
                displayName: "Good Plugin",
                script: """
                async function translate(query) {
                    return { text: 'ok:' + query.text };
                }
                """,
                timeoutSeconds: 5
            ),
            runtime: runtime
        )
        let freshResult = try await goodService.translate("hello", from: .english, to: .simplifiedChinese)
        #expect(freshResult.translatedText == "ok:hello")
    }
}
