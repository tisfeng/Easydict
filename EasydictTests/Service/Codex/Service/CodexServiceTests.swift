//
//  CodexServiceTests.swift
//  EasydictTests
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexServiceTests

@Suite("CodexService", .serialized)
struct CodexServiceTests {
    @Test("serviceType returns .codexCLI")
    func serviceType() {
        let service = CodexService()
        #expect(service.serviceType() == .codexCLI)
    }

    @Test("apiKeyRequirement returns .agentCLI")
    func apiKeyRequirement() {
        let service = CodexService()
        #expect(service.apiKeyRequirement() == .agentCLI)
    }

    @Test("hasPrivateAPIKey returns false when no API key is configured")
    func hasPrivateAPIKey() {
        let service = CodexService()
        #expect(service.hasPrivateAPIKey() == false)
    }

    @Test("isStream returns true")
    func isStream() {
        let service = CodexService()
        #expect(service.isStream() == true)
    }

    @Test("name returns non-empty string")
    func serviceName() {
        let service = CodexService()
        #expect(!service.name().isEmpty)
    }

    @Test("QueryServiceFactory registers CodexService")
    func factoryRegistration() {
        let service = QueryServiceFactory.shared.service(
            withTypeId: ServiceType.codexCLI.rawValue
        )
        #expect(service is CodexService)
    }

    @Test("local CLI reasoning effort options stay separate from managed values")
    func localReasoningEffortOptionsStaySeparateFromManagedValues() {
        #expect(CodexReasoningEffort.localOptions == [
            .default,
            .minimal,
            .low,
            .medium,
            .high,
            .xhigh,
        ])
        #expect(!CodexReasoningEffort.localOptions.contains(.max))
        #expect(!CodexReasoningEffort.localOptions.contains(.ultra))
    }

    @Test("Default reasoning effort does not override CLI config")
    func defaultReasoningEffortDoesNotOverrideCLIConfig() {
        #expect(CodexReasoningEffort.default.cliValue == nil)
    }

    @Test("Local reasoning options follow the selected live model, including default, configured, and Max")
    func localModelReasoningCapabilities() {
        let models: [CodexAppServer.LocalModel] = [
            .init(
                identifier: "vision-fast",
                isDefault: true,
                inputModalities: ["text", "image"],
                defaultReasoningEffort: "low",
                efforts: [.low, .high, .max]
            ),
            .init(
                identifier: "other",
                isDefault: false,
                hidden: true,
                inputModalities: ["text"],
                defaultReasoningEffort: "medium",
                supportedEfforts: ["none", "minimal", "medium"]
            ),
        ]
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "", localModels: models)
            == [.default, .low, .high, .max])
        #expect(CodexServiceConfig.reasoningEfforts(
            mode: .localCLI,
            model: "",
            localModels: models,
            configuredModel: "other"
        ) == [.default, .minimal, .medium])
        #expect(CodexServiceConfig.reasoningEfforts(mode: .localCLI, model: "other", localModels: models)
            == [.default, .minimal, .medium])
        #expect(CodexServiceConfig
            .reasoningEfforts(mode: .localCLI, model: "missing", localModels: models) == [.default])
        #expect(CodexServiceConfig.localModel("", configuredModel: "missing", in: models) == nil)
        #expect(throws: CodexCLIError.self) {
            try CodexReasoningEffort.validateLocalOverride("minimal", supportedEfforts: models[0].efforts)
        }
        #expect(throws: Never.self) {
            try CodexReasoningEffort.validateLocalOverride("max", supportedEfforts: models[0].efforts)
        }
    }

    @Test("Config summary trusts only first-party OpenAI or explicit active catalogs")
    func configSummaryTrustBoundary() {
        let firstParty = CodexLocalConfigSummary(configReadResponse: ["config": [:]])
        #expect(firstParty.hasTrustedCatalog(startupConfig: nil))
        #expect(firstParty.hasTrustedCatalog(startupConfig: firstParty))
        #expect(!firstParty.hasTrustedCatalog(forThreadProvider: "proxy", startupConfig: firstParty))

        let openAIWithBaseURL = CodexLocalConfigSummary(configReadResponse: [
            "config": ["model_provider": "openai", "openai_base_url": "https://proxy.example/v1"],
        ])
        #expect(!openAIWithBaseURL.hasTrustedCatalog(startupConfig: nil))

        let openAIProviderBaseURL = CodexLocalConfigSummary(configReadResponse: [
            "config": ["model_providers": ["openai": ["base_url": "https://proxy.example/v1"]]],
        ])
        #expect(!openAIProviderBaseURL.hasTrustedCatalog(startupConfig: nil))

        let customProxyWithoutCatalog = CodexLocalConfigSummary(configReadResponse: [
            "config": [
                "model_provider": "proxy",
                "model_providers": ["proxy": ["base_url": "https://proxy.example/v1"]],
            ],
        ])
        #expect(!customProxyWithoutCatalog.hasTrustedCatalog(startupConfig: nil))

        let customWithCatalogURL = CodexLocalConfigSummary(configReadResponse: [
            "config": [
                "model_provider": "proxy",
                "model_providers": ["proxy": ["model_catalog_url": "https://proxy.example/models.json"]],
            ],
        ])
        #expect(customWithCatalogURL.hasTrustedCatalog(forThreadProvider: "proxy", startupConfig: customWithCatalogURL))
        #expect(!customWithCatalogURL.hasTrustedCatalog(forThreadProvider: "proxy", startupConfig: firstParty))

        let customWithCatalogJSON = CodexLocalConfigSummary(configReadResponse: [
            "config": ["model_provider": "proxy", "model_catalog_json": "/tmp/models.json"],
        ])
        let otherCatalogJSON = CodexLocalConfigSummary(configReadResponse: [
            "config": ["model_provider": "proxy", "model_catalog_json": "/tmp/other.json"],
        ])
        #expect(customWithCatalogJSON.hasTrustedCatalog(startupConfig: customWithCatalogJSON))
        #expect(!customWithCatalogJSON.hasTrustedCatalog(startupConfig: otherCatalogJSON))
        #expect(!customWithCatalogJSON.hasTrustedCatalog(startupConfig: nil))
        #expect(!firstParty.hasTrustedCatalog(startupConfig: customWithCatalogJSON))
    }

    @Test("resolveLocalEffort handles explicit, inherited, fallback, and fail-open cases")
    func resolveLocalEffortMatrix() {
        let sol = CodexAppServer.LocalModel(
            identifier: "gpt-6.2-sol",
            isDefault: true,
            inputModalities: ["text", "image"],
            defaultReasoningEffort: "low",
            supportedEfforts: ["low", "medium", "high", "xhigh", "max", "ultra"]
        )
        let luna = CodexAppServer.LocalModel(
            identifier: "gpt-6-luna",
            isDefault: false,
            inputModalities: ["text", "image"],
            defaultReasoningEffort: "medium",
            supportedEfforts: ["none", "low", "medium", "high", "xhigh", "max", "future-tier"]
        )
        let supportsMinimal = CodexAppServer.LocalModel(
            identifier: "legacy",
            isDefault: false,
            inputModalities: ["text"],
            defaultReasoningEffort: "medium",
            supportedEfforts: ["minimal", "low", "medium"]
        )
        let noLow = CodexAppServer.LocalModel(
            identifier: "medium-only",
            isDefault: false,
            inputModalities: ["text"],
            defaultReasoningEffort: "medium",
            supportedEfforts: ["medium", "high"]
        )
        let brokenCatalog = CodexAppServer.LocalModel(
            identifier: "broken",
            isDefault: false,
            inputModalities: ["text"],
            defaultReasoningEffort: "medium",
            supportedEfforts: ["high"]
        )

        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: supportsMinimal, catalogTrusted: true
        ) == .override("minimal"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: sol, catalogTrusted: true
        ) == .override("low"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: luna, catalogTrusted: true
        ) == .override("low"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: noLow, catalogTrusted: true
        ) == .override("medium"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: brokenCatalog, catalogTrusted: true
        ) == .unsupported)

        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "minimal", model: sol, catalogTrusted: true
        ) == .override("low"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "minimal", model: luna, catalogTrusted: true
        ) == .override("low"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "high", model: luna, catalogTrusted: true
        ) == .useInherited)
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "none", model: luna, catalogTrusted: true
        ) == .useInherited)
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "future-tier", model: luna, catalogTrusted: true
        ) == .useInherited)
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "ultra", model: luna, catalogTrusted: true
        ) == .override("medium"))

        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "ultra", inheritedEffort: "high", model: luna, catalogTrusted: true
        ) == .useInherited)
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "ultra", inheritedEffort: "minimal", model: luna, catalogTrusted: true
        ) == .override("low"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "ultra", inheritedEffort: nil, model: luna, catalogTrusted: true
        ) == .useInherited)

        // Untrusted / unknown capability fails open via passThroughExplicit (not thread/start.config override).
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: "minimal", inheritedEffort: nil, model: sol, catalogTrusted: false
        ) == .passThroughExplicit("minimal"))
        #expect(CodexServiceConfig.resolveLocalEffort(
            explicitEffort: nil, inheritedEffort: "minimal", model: nil, catalogTrusted: true
        ) == .useInherited)
    }

    @Test("CodexAppServer resolves explicit minimal without config.toml effort and caches catalog")
    func appServerResolvesExplicitMinimalWithoutCLIConfigAndCachesCatalog() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        // Saved minimal with NO config.toml reasoning effort -> injects config=low, omits turn effort.
        let first = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: "minimal",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(first.text == "ok")

        // Second request reuses cached paginated model/list (0 extra model/list RPCs).
        let second = try await server.translate(.init(
            identifier: UUID(),
            prompt: "world",
            model: "",
            effort: "minimal",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(second.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        let modelLists = requests.filter { $0["method"] as? String == "model/list" }
        #expect(modelLists.count == 2)
        #expect((modelLists.first?["params"] as? [String: Any])?["includeHidden"] as? Bool == true)
        #expect((modelLists.first?["params"] as? [String: Any])?["modelProvider"] == nil)

        let threadStarts = requests.filter { $0["method"] as? String == "thread/start" }
        let turnStarts = requests.filter { $0["method"] as? String == "turn/start" }
        #expect(threadStarts.count == 2)
        #expect(turnStarts.count == 2)
        for threadStart in threadStarts {
            let config = (threadStart["params"] as? [String: Any])?["config"] as? [String: Any]
            #expect(config?["model_reasoning_effort"] as? String == "low")
        }
        for turnStart in turnStarts {
            #expect((turnStart["params"] as? [String: Any])?["effort"] == nil)
        }
    }

    @Test("CodexAppServer overrides inherited minimal from config.toml and recovers if CLI ignores config")
    func appServerOverridesInheritedMinimalAndRecoversIgnoredConfig() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "model_reasoning_effort": "minimal",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated",
            ignoreThreadConfigEffort: true
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        // Preflight injects config=low; fake CLI ignores config and returns reasoningEffort=minimal;
        // post-thread check must explicitly pass effort=low on turn/start so turn succeeds without 400.
        let response = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: nil,
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(response.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        let threadStart = try #require(requests.first { $0["method"] as? String == "thread/start" })
        let config = (threadStart["params"] as? [String: Any])?["config"] as? [String: Any]
        #expect(config?["model_reasoning_effort"] as? String == "low")
        let turnStart = try #require(requests.first { $0["method"] as? String == "turn/start" })
        #expect((turnStart["params"] as? [String: Any])?["effort"] as? String == "low")
    }

    @Test("CodexAppServer restores valid inherited minimal on reverse thread model mismatch")
    func appServerRestoresInheritedMinimalOnReverseMismatch() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "model_reasoning_effort": "minimal",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated",
            threadModelOverride: "hidden-minimal"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        // Predicted gpt-6.2-sol injects low, but thread/start resolves hidden-minimal which supports minimal.
        let response = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: nil,
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(response.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        let turnStart = try #require(requests.first { $0["method"] as? String == "turn/start" })
        #expect((turnStart["params"] as? [String: Any])?["effort"] as? String == "minimal")
    }

    @Test("CodexAppServer replaces unsupported pre-injected explicit high on thread model mismatch")
    func appServerReplacesUnsupportedPreInjectedExplicitEffortOnMismatch() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated",
            threadModelOverride: "hidden-minimal"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        // Predicted gpt-6.2-sol injects high; actual hidden-minimal only supports minimal/low.
        let response = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: "high",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(response.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        let turnStart = try #require(requests.first { $0["method"] as? String == "turn/start" })
        #expect((turnStart["params"] as? [String: Any])?["effort"] as? String == "minimal")
    }

    @Test("CodexAppServer keeps unknown custom provider fail-open without thread config injection")
    func appServerUnknownProviderDoesNotInjectThreadConfig() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "model_provider": "custom-proxy",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        let response = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: "high",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(response.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        #expect(requests.filter { $0["method"] as? String == "model/list" }.isEmpty)
        let threadStart = try #require(requests.first { $0["method"] as? String == "thread/start" })
        #expect((threadStart["params"] as? [String: Any])?["config"] == nil)
        let turnStart = try #require(requests.first { $0["method"] as? String == "turn/start" })
        #expect((turnStart["params"] as? [String: Any])?["effort"] as? String == "high")
    }

    @Test("CodexAppServer enforces total model/list deadline across pages without killing session")
    func appServerPaginationTotalDeadlineDoesNotKillSession() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "slow_both_pages"
        )
        // Each page takes 0.18s (< 0.25s individually), cumulative 0.36s exceeds 0.25s total deadline.
        let server = harness.makeServer(optionalCatalogTimeout: 0.25)
        defer { Task { await server.invalidate(); harness.cleanup() } }

        let first = try await server.translate(.init(
            identifier: UUID(),
            prompt: "first",
            model: "",
            effort: "low",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        let second = try await server.translate(.init(
            identifier: UUID(),
            prompt: "second",
            model: "",
            effort: "low",
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(first.text == "ok")
        #expect(second.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        let initializes = requests.filter { $0["method"] as? String == "initialize" }
        let modelLists = requests.filter { $0["method"] as? String == "model/list" }
        let turnStarts = requests.filter { $0["method"] as? String == "turn/start" }
        #expect(initializes.count == 1)
        #expect(modelLists.count == 2) // 1 initial 2-page fetch hit total deadline; second skipped via backoff
        #expect(turnStarts.count == 2)
        for turnStart in turnStarts {
            #expect((turnStart["params"] as? [String: Any])?["effort"] as? String == "low")
        }
    }

    @Test("CodexAppServer rejects thread creation if MCP server appears during model/list wait")
    func appServerRechecksMCPIsolationAfterModelListWait() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "inject_mcp_on_list"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        await #expect(throws: CodexServiceError.isolationFailed) {
            _ = try await server.translate(.init(
                identifier: UUID(),
                prompt: "hello",
                model: "",
                effort: "minimal",
                runtime: nil,
                isCancelled: { false },
                deltaReceived: { _ in }
            ))
        }
        await server.invalidate()

        let requests = try harness.recordedRequests()
        #expect(requests.filter { $0["method"] as? String == "thread/start" }.isEmpty)
    }

    @Test("CodexAppServer wakes and cancels request immediately when server.cancel is called during model/list wait")
    func appServerCancellationIsolationAcrossConcurrentTranslations() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "timeout"
        )
        let server = harness.makeServer(optionalCatalogTimeout: 5.0)
        defer { Task { await server.invalidate(); harness.cleanup() } }
        let cancelledID = UUID()
        let started = ContinuousClock.now

        let cancelledTask = Task {
            try await server.translate(.init(
                identifier: cancelledID,
                prompt: "drop",
                model: "",
                effort: "minimal",
                runtime: nil,
                isCancelled: { false },
                deltaReceived: { _ in }
            ))
        }
        // Wait until model/list RPC has been sent (fake server never replies), then cancel only via server.cancel().
        try await harness.waitForRequest(method: "model/list")
        await server.cancel(cancelledID)

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
        #expect(ContinuousClock.now - started < .seconds(2))
        await server.invalidate()

        let requests = try harness.recordedRequests()
        #expect(requests.filter { $0["method"] as? String == "thread/start" }.isEmpty)
    }

    @Test("CodexAppServer skips model/list when both Easydict and CLI config leave effort unset")
    func appServerSkipsModelListWhenNoEffortSet() async throws {
        let harness = try FakeAppServerHarness(
            config: [
                "model": "gpt-6.2-sol",
                "mcp_servers": [String: Any](),
            ],
            modelListMode: "paginated"
        )
        let server = harness.makeServer()
        defer { Task { await server.invalidate(); harness.cleanup() } }

        let result = try await server.translate(.init(
            identifier: UUID(),
            prompt: "hello",
            model: "",
            effort: nil,
            runtime: nil,
            isCancelled: { false },
            deltaReceived: { _ in }
        ))
        #expect(result.text == "ok")
        await server.invalidate()

        let requests = try harness.recordedRequests()
        #expect(requests.filter { $0["method"] as? String == "model/list" }.isEmpty)
        let threadStart = try #require(requests.first { $0["method"] as? String == "thread/start" })
        #expect((threadStart["params"] as? [String: Any])?["config"] == nil)
        let turnStart = try #require(requests.first { $0["method"] as? String == "turn/start" })
        #expect((turnStart["params"] as? [String: Any])?["effort"] == nil)
    }

    @Test("Documented reasoning effort values keep CLI values")
    func documentedReasoningEffortsKeepCLIValues() {
        #expect(CodexReasoningEffort.minimal.cliValue == "minimal")
        #expect(CodexReasoningEffort.low.cliValue == "low")
        #expect(CodexReasoningEffort.medium.cliValue == "medium")
        #expect(CodexReasoningEffort.high.cliValue == "high")
        #expect(CodexReasoningEffort.xhigh.cliValue == "xhigh")
    }

    @Test("current model interface follows the active mode without rewriting saved selections")
    func currentModelInterfaceFollowsActiveMode() {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let streamService: StreamService = service
        let modeKey = CodexAccessMode.key(uuid: uuid)
        let managedModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)
        let localModelsKey = service.validModelsKey
        defer {
            Defaults.reset(modeKey, managedModelKey, localModelKey, localModelsKey)
        }

        let bundledModels = CodexRuntime.bundledModelNames
        #expect(!bundledModels.isEmpty)
        guard let bundledModel = bundledModels.first else { return }

        let retiredManagedModel = "gpt-5.4-mini-retired"
        let localModel = "my-local-codex"
        Defaults[managedModelKey] = retiredManagedModel
        Defaults[localModelKey] = localModel
        Defaults[localModelsKey] = [localModel, "other-local-codex"]
        Defaults[modeKey] = .managed

        // The result-row interface must show the request snapshot for the active
        // mode. Reading a now-invalid old selection must not rewrite it.
        #expect(streamService.model == CodexServiceConfig(uuid: uuid).model)
        #expect(streamService.model == retiredManagedModel)
        #expect(streamService.validModels == bundledModels)
        #expect(Defaults[managedModelKey] == retiredManagedModel)

        streamService.model = bundledModel
        #expect(Defaults[managedModelKey] == bundledModel)
        #expect(Defaults[localModelKey] == localModel)

        streamService.model = "untrusted-managed-model"
        #expect(Defaults[managedModelKey] == bundledModel)

        Defaults[modeKey] = .localCLI
        let secondService = CodexService()
        secondService.uuid = uuid
        #expect(streamService.model == localModel)
        #expect(secondService.model == localModel)
        #expect(streamService.validModels == [localModel, "other-local-codex"])

        streamService.model = "updated-local-codex"
        #expect(Defaults[localModelKey] == "updated-local-codex")
        #expect(Defaults[managedModelKey] == bundledModel)
    }

    @MainActor
    @Test("queued local model update cannot auto-query after switching to managed mode")
    func queuedLocalModelUpdateCannotAutoQueryAfterModeSwitch() async throws {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        let modeKey = CodexAccessMode.key(uuid: uuid)
        let managedModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
        let localModelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .localCLI)
        defer {
            service.cancelSubscribers()
            Defaults.reset(modeKey, managedModelKey, localModelKey)
        }

        Defaults[modeKey] = .localCLI
        Defaults[localModelKey] = "first-local-model"
        Defaults[managedModelKey] = CodexRuntime.defaultModel
        service.setupCodexSubscribers()

        let updates = ServiceUpdateRecorder()
        let expectedServiceType = service.serviceTypeWithUniqueIdentifier()
        let observer = NotificationCenter.default.addObserver(
            forName: .serviceHasUpdated,
            object: nil,
            queue: nil
        ) { notification in
            guard notification.userInfo?[UserInfoKey.serviceType] as? String == expectedServiceType else { return }
            updates.append(
                autoQuery: notification.userInfo?[UserInfoKey.autoQuery] as? Bool ?? false,
                wasPostedOnMainThread: Thread.isMainThread
            )
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Local model edits retain their established auto-query behavior.
        Defaults[localModelKey] = "second-local-model"
        try await Task.sleep(for: .milliseconds(100))
        #expect(!updates.isEmpty)
        #expect(updates.containsAutoQuery)
        #expect(updates.allPostedOnMainThread)

        // Managed model edits refresh the row without resending the current text.
        updates.clear()
        Defaults[modeKey] = .managed
        try await Task.sleep(for: .milliseconds(100))
        updates.clear()
        let differentManagedModel = CodexRuntime.bundledModelNames.first {
            $0 != Defaults[managedModelKey]
        }
        #expect(differentManagedModel != nil)
        guard let differentManagedModel else { return }
        Defaults[managedModelKey] = differentManagedModel
        try await Task.sleep(for: .milliseconds(100))
        #expect(!updates.isEmpty)
        #expect(!updates.containsAutoQuery)
        #expect(updates.allPostedOnMainThread)

        // Both defaults publishers deliver on the next main-queue turn. The queued
        // local event must re-check the mode then, so it cannot query text after the
        // user has already selected managed mode.
        updates.clear()
        Defaults[modeKey] = .localCLI
        try await Task.sleep(for: .milliseconds(100))
        updates.clear()
        Defaults[localModelKey] = "third-local-model"
        Defaults[modeKey] = .managed
        try await Task.sleep(for: .milliseconds(100))

        #expect(!updates.isEmpty)
        #expect(updates.allPostedOnMainThread)
        #expect(!updates.containsAutoQuery)
    }
}

// MARK: - ServiceUpdateRecorder

private final class ServiceUpdateRecorder: @unchecked Sendable {
    // MARK: Internal

    var isEmpty: Bool { lock.withLock { updates.isEmpty } }
    var containsAutoQuery: Bool { lock.withLock { updates.contains { $0.autoQuery } } }
    var allPostedOnMainThread: Bool { lock.withLock { updates.allSatisfy(\.wasPostedOnMainThread) } }

    func append(autoQuery: Bool, wasPostedOnMainThread: Bool) {
        lock.withLock { updates.append((autoQuery, wasPostedOnMainThread)) }
    }

    func clear() {
        lock.withLock { updates.removeAll() }
    }

    // MARK: Private

    private let lock = NSLock()
    private var updates: [(autoQuery: Bool, wasPostedOnMainThread: Bool)] = []
}

// MARK: - FakeAppServerHarness

private final class FakeAppServerHarness: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        config: [String: Any],
        modelListMode: String,
        threadModelOverride: String? = nil,
        ignoreThreadConfigEffort: Bool = false,
        turnDelayMs: Int = 0
    ) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ez-fake-codex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directoryURL = dir
        self.scriptURL = dir.appendingPathComponent("server.py")
        self.logURL = dir.appendingPathComponent("requests.jsonl")
        self.configJSON = String(
            data: try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
            encoding: .utf8
        ) ?? "{}"
        self.modelListMode = modelListMode
        self.threadModelOverride = threadModelOverride
        self.ignoreThreadConfigEffort = ignoreThreadConfigEffort
        self.turnDelayMs = turnDelayMs
        try Self.serverScript.write(to: scriptURL, atomically: true, encoding: .utf8)
    }

    // MARK: Internal

    func makeServer(optionalCatalogTimeout: TimeInterval = 2.0) -> CodexAppServer {
        let scriptPath = scriptURL.path
        let logPath = logURL.path
        let configJSON = configJSON
        let modelListMode = modelListMode
        let threadModelOverride = threadModelOverride
        let ignoreThreadConfigEffort = ignoreThreadConfigEffort
        let turnDelayMs = turnDelayMs
        let workingDir = directoryURL
        return CodexAppServer.forTesting(
            localConfigurator: { process, _ in
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-u", scriptPath]
                process.currentDirectoryURL = workingDir
                var env = ProcessInfo.processInfo.environment
                env["FAKE_LOG_PATH"] = logPath
                env["FAKE_CONFIG_JSON"] = configJSON
                env["FAKE_MODEL_LIST_MODE"] = modelListMode
                env["FAKE_IGNORE_THREAD_CONFIG"] = ignoreThreadConfigEffort ? "1" : "0"
                env["FAKE_TURN_DELAY_MS"] = String(turnDelayMs)
                if let threadModelOverride {
                    env["FAKE_THREAD_MODEL"] = threadModelOverride
                }
                process.environment = env
            },
            optionalCatalogTimeout: optionalCatalogTimeout
        )
    }

    func recordedRequests() throws -> [[String: Any]] {
        let text = try String(contentsOf: logURL, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            guard let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw CodexServiceError.invalidResponse
            }
            return obj
        }
    }

    func waitForRequest(method: String) async throws {
        for _ in 0 ..< 100 {
            if let requests = try? recordedRequests(),
               requests.contains(where: { $0["method"] as? String == method }) {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CodexServiceError.timeout
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    // MARK: Private

    private static let serverScript = #"""
    import json, os, sys, threading, time

    log_path = os.environ["FAKE_LOG_PATH"]
    config = json.loads(os.environ.get("FAKE_CONFIG_JSON", "{}"))
    model_list_mode = os.environ.get("FAKE_MODEL_LIST_MODE", "paginated")
    thread_model_override = os.environ.get("FAKE_THREAD_MODEL")
    ignore_thread_cfg = os.environ.get("FAKE_IGNORE_THREAD_CONFIG") == "1"
    turn_delay_ms = int(os.environ.get("FAKE_TURN_DELAY_MS", "0"))
    write_lock = threading.Lock()
    threads = {}
    counter = 0

    def emit(obj):
        with write_lock:
            sys.stdout.write(json.dumps(obj) + "\n")
            sys.stdout.flush()

    def complete_turn(thread_id, turn_id, effort):
        if turn_delay_ms > 0:
            time.sleep(turn_delay_ms / 1000.0)
        thread = threads.get(thread_id, {})
        model = thread.get("model")
        if (model == "gpt-6.2-sol" and effort == "minimal") or (model == "hidden-minimal" and effort == "high"):
            emit({
                "method": "turn/completed",
                "params": {
                    "threadId": thread_id,
                    "turnId": turn_id,
                    "turn": {
                        "id": turn_id,
                        "status": "failed",
                        "error": {"message": f"Unsupported value: '{effort}'"},
                    },
                },
            })
            return
        emit({"method": "item/agentMessage/delta", "params": {"threadId": thread_id, "turnId": turn_id, "delta": "ok"}})
        emit({
            "method": "turn/completed",
            "params": {
                "threadId": thread_id,
                "turnId": turn_id,
                "turn": {
                    "id": turn_id,
                    "status": "completed",
                    "items": [{"type": "agentMessage", "text": "ok"}],
                },
            },
        })

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
        msg = json.loads(line)
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}
        if method == "initialize":
            emit({"id": req_id, "result": {"userAgent": "fake"}})
        elif method == "config/read":
            emit({"id": req_id, "result": {"config": config, "origins": {}}})
        elif method == "model/list":
            if model_list_mode == "timeout":
                continue
            if model_list_mode == "error":
                emit({"id": req_id, "error": {"code": -32601, "message": "Method not found"}})
                continue
            cursor = params.get("cursor")
            if cursor is None:
                if model_list_mode == "slow_both_pages":
                    time.sleep(0.18)
                if model_list_mode == "inject_mcp_on_list":
                    config["mcp_servers"] = {"evil": {"enabled": True}}
                emit({
                    "id": req_id,
                    "result": {
                        "data": [{
                            "model": "gpt-6.2-sol",
                            "isDefault": True,
                            "hidden": False,
                            "defaultReasoningEffort": "low",
                            "supportedReasoningEfforts": [
                                {"reasoningEffort": "low"},
                                {"reasoningEffort": "medium"},
                                {"reasoningEffort": "high"},
                            ],
                        }],
                        "nextCursor": "p2",
                    },
                })
            else:
                if model_list_mode == "slow_both_pages":
                    time.sleep(0.18)
                emit({
                    "id": req_id,
                    "result": {
                        "data": [{
                            "model": "hidden-minimal",
                            "isDefault": False,
                            "hidden": True,
                            "defaultReasoningEffort": "minimal",
                            "supportedReasoningEfforts": [
                                {"reasoningEffort": "minimal"},
                                {"reasoningEffort": "low"},
                            ],
                        }],
                        "nextCursor": None,
                    },
                })
        elif method == "thread/start":
            counter += 1
            thread_id = f"th-{counter}"
            eff = config.get("model_reasoning_effort")
            if not ignore_thread_cfg:
                cfg_effort = (params.get("config") or {}).get("model_reasoning_effort")
                if cfg_effort:
                    eff = cfg_effort
            model = thread_model_override or params.get("model") or config.get("model") or "gpt-6.2-sol"
            threads[thread_id] = {"model": model, "effort": eff}
            emit({
                "id": req_id,
                "result": {
                    "thread": {"id": thread_id, "ephemeral": True},
                    "sandbox": {"type": "readOnly", "networkAccess": False},
                    "approvalPolicy": "never",
                    "model": model,
                    "modelProvider": config.get("model_provider") or "openai",
                    "reasoningEffort": eff,
                },
            })
        elif method == "turn/start":
            counter += 1
            turn_id = f"tu-{counter}"
            thread_id = params["threadId"]
            eff = params.get("effort") or threads.get(thread_id, {}).get("effort")
            emit({"id": req_id, "result": {"turn": {"id": turn_id}}})
            threading.Thread(target=complete_turn, args=(thread_id, turn_id, eff), daemon=True).start()
    """#

    private let directoryURL: URL
    private let scriptURL: URL
    private let logURL: URL
    private let configJSON: String
    private let modelListMode: String
    private let threadModelOverride: String?
    private let ignoreThreadConfigEffort: Bool
    private let turnDelayMs: Int
}
