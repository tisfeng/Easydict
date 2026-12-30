//
//  PluginRuntimeTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - LockedBox

private final class LockedBox<Value>: @unchecked Sendable {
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

// MARK: - StubHTTPTransport

/// Lightweight deterministic transport for exercising the full JS -> XPC -> Host -> PluginHTTPClient
/// pipeline without relying on external network availability or URLProtocol interception.
private final class StubHTTPTransport: PluginHTTPTransport, @unchecked Sendable {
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

// MARK: - PluginRuntimeTests

@Suite("Plugin Runtime Phase 0 Prototype", .serialized)
struct PluginRuntimeTests {
    // MARK: Internal

    // MARK: - Gate 1 & 2: Normal JS Execution + Web APIs over XPC

    @Test("Normal async JS translate execution returns text, detectedLanguage, and dictionary over XPC")
    func testNormalAsyncJSExecution() async throws {
        let runtime = PluginRuntimeManager()
        let script = """
        async function translate(query) {
            return {
                text: `Hello ${query.text} (${query.from}->${query.to})`,
                detectedLanguage: 'en',
                dictionary: {
                    phonetics: [{ word: query.text, language: 'en', text: '/həˈloʊ/', accent: 'US' }],
                    definitions: [{ partOfSpeech: 'interjection', meanings: ['used as a greeting'] }],
                    tags: ['common'],
                    etymology: 'Old English',
                },
            };
        }
        """

        let request = PluginExecutionRequest(
            pluginID: "test.normal",
            script: script,
            query: PluginTranslateQuery(text: "world", from: "auto", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        let result = try await runtime.execute(request, networkPolicy: PluginNetworkPolicy())

        #expect(result.text == "Hello world (auto->zh-Hans)")
        #expect(result.detectedLanguage == "en")
        #expect(result.dictionary?.phonetics?.first?.text == "/həˈloʊ/")
        #expect(result.dictionary?.definitions?.first?.meanings == ["used as a greeting"])
        #expect(result.dictionary?.tags == ["common"])
        #expect(result.dictionary?.etymology == "Old English")
    }

    @Test("Core Web APIs work inside sandboxed PluginRunner")
    func testCoreWebAPIs() async throws {
        let capturedLogs = LockedBox<[(String, String, String)]>([])

        let runtime = PluginRuntimeManager(
            logHandler: { level, pluginID, message in
                capturedLogs.withValue { logs in
                    logs.append((level, pluginID, message))
                }
            }
        )

        let script = """
        async function translate(query) {
            console.log('start', query.text);
            console.warn('check');
            console.error('sample');

            const u = new URL('https://api.example.com:8443/v1/translate?a=1#frag');
            u.searchParams.set('q', query.text);
            u.searchParams.append('tag', 'x');
            u.searchParams.append('tag', 'y');
            const params = new URLSearchParams(u.search);

            const encodedB64 = btoa('Easydict-123');
            const decodedB64 = atob(encodedB64);

            const utf8Bytes = new TextEncoder().encode('你好 Easy');
            const utf8Roundtrip = new TextDecoder('utf-8').decode(utf8Bytes);

            let cancelledTimerFired = false;
            const t1 = setTimeout(() => { cancelledTimerFired = true; }, 10);
            clearTimeout(t1);

            await new Promise((resolve) => setTimeout(resolve, 30));

            const controller = new AbortController();
            let abortListenerFired = false;
            controller.signal.addEventListener('abort', () => { abortListenerFired = true; });
            controller.abort('done');

            return {
                text: JSON.stringify({
                    origin: u.origin,
                    pathname: u.pathname,
                    hash: u.hash,
                    q: params.get('q'),
                    tags: params.getAll('tag'),
                    decodedB64,
                    utf8Roundtrip,
                    utf8Length: utf8Bytes.length,
                    cancelledTimerFired,
                    aborted: controller.signal.aborted,
                    abortListenerFired,
                }),
            };
        }
        """

        let request = PluginExecutionRequest(
            pluginID: "test.webapis",
            script: script,
            query: PluginTranslateQuery(text: "hello world", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5
        )
        let result = try await runtime.execute(request, networkPolicy: PluginNetworkPolicy())
        let data = try #require(result.text.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(json["origin"] as? String == "https://api.example.com:8443")
        #expect(json["pathname"] as? String == "/v1/translate")
        #expect(json["hash"] as? String == "#frag")
        #expect(json["q"] as? String == "hello world")
        #expect(json["tags"] as? [String] == ["x", "y"])
        #expect(json["decodedB64"] as? String == "Easydict-123")
        #expect(json["utf8Roundtrip"] as? String == "你好 Easy")
        #expect(json["utf8Length"] as? Int == 11)
        #expect(json["cancelledTimerFired"] as? Bool == false)
        #expect(json["aborted"] as? Bool == true)
        #expect(json["abortListenerFired"] as? Bool == true)

        let logs = capturedLogs.withValue { $0 }
        #expect(logs.contains { $0.0 == "log" && $0.1 == "test.webapis" && $0.2 == "start hello world" })
        #expect(logs.contains { $0.0 == "warn" && $0.2 == "check" })
        #expect(logs.contains { $0.0 == "error" && $0.2 == "sample" })
    }

    // MARK: - Gate 3: Host-Proxied HTTP, Allowlist, VaporServer Port Block, Credentials, Crypto, Size Limit, Cancellation

    @Test(
        "Host-proxied fetch enforces allowlist, injects credentials, computes host-side crypto, and blocks VaporServer port"
    )
    func testHostProxiedHTTPAndCryptoOverXPC() async throws {
        let transport = StubHTTPTransport { request, _, _ in
            let responseDict: [String: Any] = [
                "url": request.url?.absoluteString ?? "",
                "method": request.httpMethod ?? "",
                "auth": request.value(forHTTPHeaderField: "Authorization") ?? "",
                "apiKey": request.value(forHTTPHeaderField: "X-Api-Key") ?? "",
                "sig": request.value(forHTTPHeaderField: "X-Signature") ?? "",
            ]
            let bodyData = try JSONSerialization.data(withJSONObject: responseDict)
            return PluginHTTPResponse(
                status: 200,
                statusText: "OK",
                url: request.url?.absoluteString ?? "",
                headers: ["content-type": "application/json"],
                bodyBase64: bodyData.base64EncodedString()
            )
        }

        let credentialStore = PluginCredentialStore()
        credentialStore.setCredential(
            .bearer(token: "secret-bearer-token", allowedOrigin: "https://api.example.com"),
            pluginID: "test.http",
            credentialID: "auth_bearer"
        )
        credentialStore.setCredential(
            .header(name: "X-Api-Key", value: "header-key-999", allowedOrigin: "http://127.0.0.1:11434"),
            pluginID: "test.http",
            credentialID: "local_key"
        )
        credentialStore.setCredential(
            .query(name: "token", value: "query-secret", allowedOrigin: "http://192.168.1.50:9000"),
            pluginID: "test.http",
            credentialID: "intranet_query"
        )
        credentialStore.setCredential(
            .secret(value: "hmac-top-secret"),
            pluginID: "test.http",
            credentialID: "signing_secret"
        )

        let httpClient = PluginHTTPClient(credentialStore: credentialStore, transport: transport)
        let runtime = PluginRuntimeManager(httpClient: httpClient)

        let vaporPort = 8080
        let policy = makeHTTPTestPolicy(vaporPort: vaporPort)
        let script = Self.httpAndCryptoTestScript

        let request = PluginExecutionRequest(
            pluginID: "test.http",
            script: script,
            query: PluginTranslateQuery(text: "hello", from: "en", to: "zh-Hans"),
            timeoutSeconds: 5,
            allowedSigningAlgorithms: ["hmac-sha256"]
        )
        let result = try await runtime.execute(request, networkPolicy: policy)
        let data = try #require(result.text.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let j1 = try #require(json["j1"] as? [String: Any])
        #expect(j1["auth"] as? String == "Bearer secret-bearer-token")
        #expect((j1["sig"] as? String)?.count == 64)

        let j2 = try #require(json["j2"] as? [String: Any])
        #expect(j2["apiKey"] as? String == "header-key-999")

        let j3 = try #require(json["j3"] as? [String: Any])
        #expect((j3["url"] as? String)?.contains("token=query-secret") == true)

        // Known standard test vectors for MD5("abc") and SHA256("abc").
        #expect(json["md5Hex"] as? String == "900150983cd24fb0d6963f7d28e17f72")
        #expect(json["sha256Hex"] as? String == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let blocked = try #require(json["blockedResults"] as? [String: String])
        #expect(blocked["vaporLocalhost"] == "BLOCKED")
        #expect(blocked["vaporIPv4"] == "BLOCKED")
        #expect(blocked["vaporIPv6"] == "BLOCKED")
        #expect(blocked["unlistedOrigin"] == "BLOCKED")
        #expect(blocked["publicHTTP"] == "BLOCKED")
        #expect(blocked["wrongMethod"] == "BLOCKED")
        #expect(blocked["wrongPath"] == "BLOCKED")

        // Verify ephemeral URLSession configuration disables shared app cookies.
        let sessionConfig = URLSessionPluginHTTPTransport.makeEphemeralConfiguration()
        #expect(sessionConfig.httpShouldSetCookies == false)
        #expect(sessionConfig.httpCookieAcceptPolicy == .never)
        #expect(sessionConfig.httpCookieStorage == nil)
        #expect(sessionConfig.urlCredentialStorage == nil)
        #expect(sessionConfig.urlCache == nil)
    }

    @Test("Host HTTP client enforces 5 MB response limit and AbortController cancels in-flight fetch")
    func testResponseSizeLimitAndFetchCancellation() async throws {
        // 1. Response size limit check (> 5 MB rejected).
        let oversizedData = Data(repeating: 0x41, count: PluginXPCConstants.maxHTTPResponseBytes + 1)
        let oversizedTransport = StubHTTPTransport { request, _, _ in
            PluginHTTPResponse(
                status: 200,
                statusText: "OK",
                url: request.url?.absoluteString ?? "",
                headers: [:],
                bodyBase64: oversizedData.base64EncodedString()
            )
        }
        let oversizedClient = PluginHTTPClient(transport: oversizedTransport)
        let policy = PluginNetworkPolicy(rules: [
            PluginNetworkRule(scheme: "https", host: "api.example.com"),
        ])

        do {
            _ = try await oversizedClient.perform(
                PluginHTTPRequest(pluginID: "test.size", url: "https://api.example.com/large"),
                policy: policy
            )
            Issue.record("Expected responseTooLarge error for payload exceeding 5 MB")
        } catch let error as PluginError {
            #expect(error.code == .responseTooLarge)
        }

        // 2. AbortController cancels an in-flight host-proxied fetch over XPC.
        let transportWasCancelled = LockedBox(false)

        let slowTransport = StubHTTPTransport { request, _, _ in
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return PluginHTTPResponse(
                    status: 200,
                    statusText: "OK",
                    url: request.url?.absoluteString ?? "",
                    headers: [:],
                    bodyBase64: ""
                )
            } catch is CancellationError {
                transportWasCancelled.withValue { $0 = true }
                throw CancellationError()
            }
        }

        let runtime = PluginRuntimeManager(httpClient: PluginHTTPClient(transport: slowTransport))
        let script = """
        async function translate(query) {
            const controller = new AbortController();
            setTimeout(() => controller.abort('user-aborted'), 80);
            try {
                await fetch('https://api.example.com/slow', { signal: controller.signal });
                return { text: 'NOT_ABORTED' };
            } catch (err) {
                return { text: 'ABORTED:' + String(err) };
            }
        }
        """

        let result = try await runtime.execute(
            PluginExecutionRequest(
                pluginID: "test.abort",
                script: script,
                query: PluginTranslateQuery(text: "hi", from: "en", to: "zh-Hans"),
                timeoutSeconds: 5
            ),
            networkPolicy: policy
        )
        #expect(result.text.hasPrefix("ABORTED:"))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(transportWasCancelled.withValue { $0 } == true)
    }

    // MARK: - Gate 4: Infinite-Loop Watchdog Hard Kill & Runner Recovery

    @Test(
        "Infinite loop triggers watchdog timeout, terminates stuck PluginRunner process, and recovers on a fresh process"
    )
    func testInfiniteLoopWatchdogKillAndRecovery() async throws {
        let runtime = PluginRuntimeManager()

        let pidBeforeLoop = try await runtime.currentRunnerPID()
        #expect(pidBeforeLoop > 0)
        #expect(pidBeforeLoop != getpid())

        let infiniteLoopScript = """
        async function translate(query) {
            while (true) {}
        }
        """

        do {
            _ = try await runtime.execute(
                PluginExecutionRequest(
                    pluginID: "test.loop",
                    script: infiniteLoopScript,
                    query: PluginTranslateQuery(text: "stuck", from: "en", to: "zh-Hans"),
                    timeoutSeconds: 0.4
                ),
                networkPolicy: PluginNetworkPolicy()
            )
            Issue.record("Expected timeout error for infinite loop script")
        } catch let error as PluginError {
            #expect(error.code == .timeout)
        }

        // Subsequent normal query must succeed cleanly on a freshly spawned PluginRunner process.
        let recoveryScript = """
        async function translate(query) {
            return { text: 'recovered:' + query.text };
        }
        """

        let recoveredResult = try await runtime.execute(
            PluginExecutionRequest(
                pluginID: "test.recovery",
                script: recoveryScript,
                query: PluginTranslateQuery(text: "ok", from: "en", to: "zh-Hans"),
                timeoutSeconds: 5
            ),
            networkPolicy: PluginNetworkPolicy()
        )
        #expect(recoveredResult.text == "recovered:ok")

        let pidAfterRecovery = try await runtime.currentRunnerPID()
        #expect(pidAfterRecovery > 0)
        #expect(pidAfterRecovery != pidBeforeLoop)
    }

    // MARK: - Gate 5 & 6: PluginQueryService Lifecycle, QueryServiceFactory Hook, & Stale-Result Protection

    @Test("PluginQueryService integrates cleanly with QueryServiceFactory and protects against stale/cancelled results")
    func testPluginQueryServiceLifecycleAndStaleProtection() async throws {
        let factory = QueryServiceFactory.shared
        let echoDef = PluginDefinition(
            id: "test.echo",
            displayName: "Plugin Test (Echo)",
            script: """
            async function translate(query) {
                return {
                    text: `[${query.from}->${query.to}] ${query.text}`,
                    detectedLanguage: query.from === 'auto' ? 'en' : query.from,
                };
            }
            """
        )

        #expect(factory.service(withTypeId: echoDef.serviceType.rawValue) == nil)

        factory.registerDynamicService(
            DynamicServiceRegistration(
                serviceType: echoDef.serviceType,
                title: echoDef.displayName,
                apiKeyRequirement: .none,
                makeService: { PluginQueryService(definition: echoDef) }
            )
        )
        defer { factory.unregisterDynamicService(serviceType: echoDef.serviceType) }

        let metadata = try #require(factory.metadata(withTypeId: echoDef.serviceType.rawValue))
        #expect(metadata.title == "Plugin Test (Echo)")
        #expect(metadata.apiKeyRequirement == .none)

        let service = try #require(factory.service(withTypeId: echoDef.serviceType.rawValue) as? PluginQueryService)
        let queryModel = makeQueryModel(text: "bonjour", from: .french, to: .english)
        let result = try await service.startQuery(queryModel)
        #expect(result.translatedText == "[fr->en] bonjour")

        // Stale-result protection & cancellation test:
        // Start a slow query, then immediately resetServiceResult() and run a fast query.
        // The slow query must be cancelled / ignored and never overwrite the newer query's result.
        let slowAndFastScript = """
        async function translate(query) {
            const delay = query.text === 'slow' ? 500 : 10;
            await new Promise((resolve) => setTimeout(resolve, delay));
            return { text: 'result:' + query.text };
        }
        """
        let testDef = PluginDefinition(
            id: "test.stale",
            displayName: "Stale Test Plugin",
            script: slowAndFastScript
        )
        let staleService = PluginQueryService(definition: testDef)
        staleService.resetServiceResult()

        let slowModel = makeQueryModel(text: "slow", from: .english, to: .simplifiedChinese)
        let slowTask = Task {
            try await staleService.startQuery(slowModel)
        }

        // Allow the slow request to enter XPC execution, then supersede it with a reset + fast query.
        try await Task.sleep(nanoseconds: 60_000_000)
        staleService.resetServiceResult()
        staleService.cancelStream()

        let fastModel = makeQueryModel(text: "fast", from: .english, to: .simplifiedChinese)
        let fastResult = try await staleService.startQuery(fastModel)
        #expect(fastResult.translatedText == "result:fast")

        // Wait for the superseded slow task to finish and verify it did NOT overwrite `staleService.result`.
        _ = try? await slowTask.value
        #expect(staleService.result?.translatedText == "result:fast")
    }

    // MARK: Private

    private static let httpAndCryptoTestScript = """
    async function translate(query) {
        const sig = await easydict.crypto.hmacSha256({ secretRef: 'signing_secret' }, query.text, 'hex');
        const md5Hex = await easydict.crypto.md5('abc', 'hex');
        const sha256Hex = await easydict.crypto.sha256('abc', 'hex');

        const r1 = await fetch('https://api.example.com/v2/translate', {
            method: 'POST',
            headers: { 'X-Signature': sig },
            body: JSON.stringify({ q: query.text }),
            credentialID: 'auth_bearer',
        });
        const j1 = await r1.json();

        const r2 = await fetch('http://127.0.0.1:11434/api/tags', {
            method: 'GET',
            credentialID: 'local_key',
        });
        const j2 = await r2.json();

        const r3 = await fetch('http://192.168.1.50:9000/translate', {
            method: 'GET',
            credentialID: 'intranet_query',
        });
        const j3 = await r3.json();

        const blockedResults = {};
        for (const [label, targetURL, method] of [
            ['vaporLocalhost', 'http://localhost:8080/translate', 'POST'],
            ['vaporIPv4', 'http://127.0.0.1:8080/translate', 'POST'],
            ['vaporIPv6', 'http://[::1]:8080/translate', 'POST'],
            ['unlistedOrigin', 'https://evil.example.net/steal', 'GET'],
            ['publicHTTP', 'http://api.example.com/v2/translate', 'POST'],
            ['wrongMethod', 'https://api.example.com/v2/translate', 'GET'],
            ['wrongPath', 'https://api.example.com/v1/admin', 'POST'],
        ]) {
            try {
                await fetch(targetURL, { method });
                blockedResults[label] = 'UNEXPECTED_ALLOW';
            } catch (err) {
                blockedResults[label] = 'BLOCKED';
            }
        }

        return {
            text: JSON.stringify({ j1, j2, j3, md5Hex, sha256Hex, blockedResults }),
        };
    }
    """

    private func makeQueryModel(
        text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    )
        -> QueryModel {
        let model = QueryModel()
        model.inputText = text
        model.userSourceLanguage = from
        model.userTargetLanguage = to
        return model
    }

    private func makeHTTPTestPolicy(vaporPort: Int) -> PluginNetworkPolicy {
        // Intentionally include localhost:8080 in allowlist to prove VaporServer port is STILL unconditionally blocked!
        PluginNetworkPolicy(
            rules: [
                PluginNetworkRule(
                    scheme: "https",
                    host: "api.example.com",
                    allowedMethods: ["POST"],
                    allowedPathPrefixes: ["/v2"]
                ),
                PluginNetworkRule(
                    scheme: "http",
                    host: "127.0.0.1",
                    port: 11434,
                    allowedMethods: ["GET"],
                    allowedPathPrefixes: ["/api"]
                ),
                PluginNetworkRule(
                    scheme: "http",
                    host: "192.168.1.50",
                    port: 9000,
                    allowedMethods: ["GET"],
                    allowedPathPrefixes: ["/translate"]
                ),
                PluginNetworkRule(
                    scheme: "http",
                    host: "localhost",
                    port: vaporPort,
                    allowedMethods: ["POST"],
                    allowedPathPrefixes: ["/"]
                ),
                PluginNetworkRule(
                    scheme: "http",
                    host: "127.0.0.1",
                    port: vaporPort,
                    allowedMethods: ["POST"],
                    allowedPathPrefixes: ["/"]
                ),
                PluginNetworkRule(
                    scheme: "http",
                    host: "::1",
                    port: vaporPort,
                    allowedMethods: ["POST"],
                    allowedPathPrefixes: ["/"]
                ),
            ],
            blockedLocalPorts: [vaporPort]
        )
    }
}
