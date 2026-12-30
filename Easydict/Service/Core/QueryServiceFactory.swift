//
//  QueryServiceFactory.swift
//  Easydict
//
//  Created by tisfeng on 2025/12/16.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - ServiceIdentifier

/// A stored service ID is the service type followed by an optional "#instance" suffix.
struct ServiceIdentifier {
    // MARK: Lifecycle

    init(_ value: String) {
        guard let separator = value.firstIndex(of: "#") else {
            self.serviceType = ServiceType(rawValue: value)
            self.uuid = ""
            return
        }
        self.serviceType = ServiceType(rawValue: String(value[..<separator]))
        self.uuid = String(value[value.index(after: separator)...])
    }

    // MARK: Internal

    let serviceType: ServiceType
    let uuid: String
}

// MARK: - QueryServiceMetadata

struct QueryServiceMetadata {
    let serviceType: ServiceType
    let uuid: String
    let title: String
    let apiKeyRequirement: ServiceAPIKeyRequirement
    let isStream: Bool
    let allowsMultipleInstances: Bool
}

// MARK: - DynamicServiceRegistration

/// Registration descriptor for dynamically added services (such as JavaScript plugins).
public struct DynamicServiceRegistration: Sendable {
    // MARK: Lifecycle

    public init(
        serviceType: ServiceType,
        title: String,
        apiKeyRequirement: ServiceAPIKeyRequirement = .none,
        isStream: Bool = false,
        allowsMultipleInstances: Bool = false,
        makeService: @escaping @Sendable () -> QueryService
    ) {
        self.serviceType = serviceType
        self.title = title
        self.apiKeyRequirement = apiKeyRequirement
        self.isStream = isStream
        self.allowsMultipleInstances = allowsMultipleInstances
        self.makeService = makeService
    }

    // MARK: Public

    public let serviceType: ServiceType
    public let title: String
    public let apiKeyRequirement: ServiceAPIKeyRequirement
    public let isStream: Bool
    public let allowsMultipleInstances: Bool
    public let makeService: @Sendable () -> QueryService
}

// MARK: - ServiceRegistration

private struct ServiceRegistration {
    // MARK: Lifecycle

    init(
        _ serviceType: ServiceType,
        _ serviceClass: QueryService.Type,
        _ titleKey: String,
        apiKeyRequirement: ServiceAPIKeyRequirement = .userProvided,
        allowsMultipleInstances: Bool = false
    ) {
        self.serviceType = serviceType
        self.serviceClass = serviceClass
        self.titleKey = titleKey
        self.apiKeyRequirement = apiKeyRequirement
        self.allowsMultipleInstances = allowsMultipleInstances
    }

    // MARK: Internal

    let serviceType: ServiceType
    let serviceClass: QueryService.Type
    let titleKey: String
    let apiKeyRequirement: ServiceAPIKeyRequirement
    let allowsMultipleInstances: Bool
}

// MARK: - QueryServiceFactory

/// A registry that maps `ServiceType` identifiers to their corresponding `QueryService` subclasses.
public final class QueryServiceFactory {
    // MARK: Public

    /// Shared singleton instance.
    public static let shared = QueryServiceFactory()

    public func registerDynamicService(_ registration: DynamicServiceRegistration) {
        dynamicLock.withLock {
            dynamicRegistrations[registration.serviceType] = registration
            if !dynamicRegistrationOrder.contains(registration.serviceType) {
                dynamicRegistrationOrder.append(registration.serviceType)
            }
        }
    }

    public func unregisterDynamicService(serviceType: ServiceType) {
        dynamicLock.withLock {
            dynamicRegistrations.removeValue(forKey: serviceType)
            dynamicRegistrationOrder.removeAll { $0 == serviceType }
        }
    }

    // MARK: Internal

    var allServiceTypes: [ServiceType] {
        let dynamicTypes = dynamicLock.withLock { dynamicRegistrationOrder }
        return serviceRegistrations.map(\.serviceType) + dynamicTypes
    }

    var allServiceTypeIDs: [String] {
        allServiceTypes.map(\.rawValue)
    }

    func service(withTypeId typeIdIfHave: String) -> QueryService? {
        let identifier = ServiceIdentifier(typeIdIfHave)

        if let serviceClass = registration(for: identifier.serviceType)?.serviceClass {
            let service = serviceClass.init()
            service.uuid = identifier.uuid
            return service
        }

        if let dynamic = dynamicRegistration(for: identifier.serviceType) {
            let service = dynamic.makeService()
            service.uuid = identifier.uuid
            return service
        }

        return nil
    }

    /// Resolves a built-in service by case-insensitive public ID (e.g. `"google"` -> `.google`,
    /// `"apple"` -> `.apple`, `"bing"` -> `.bing`). Strictly excludes dynamic/plugin services.
    func builtInService(matchingPublicID rawID: String) -> QueryService? {
        guard let registration = builtInRegistration(matchingPublicID: rawID) else {
            return nil
        }
        return registration.serviceClass.init()
    }

    func builtInServiceType(matchingPublicID rawID: String) -> ServiceType? {
        builtInRegistration(matchingPublicID: rawID)?.serviceType
    }

    func services(fromTypes types: [String]) -> [QueryService] {
        types.compactMap { service(withTypeId: $0) }
    }

    func isStreamService(typeIdIfHave: String) -> Bool {
        let serviceType = ServiceIdentifier(typeIdIfHave).serviceType
        if let serviceClass = registration(for: serviceType)?.serviceClass {
            return serviceClass is StreamService.Type
        }
        return dynamicRegistration(for: serviceType)?.isStream ?? false
    }

    func metadata(withTypeId typeIdIfHave: String) -> QueryServiceMetadata? {
        let identifier = ServiceIdentifier(typeIdIfHave)
        if let registration = registration(for: identifier.serviceType) {
            return QueryServiceMetadata(
                serviceType: registration.serviceType,
                uuid: identifier.uuid,
                title: title(
                    for: registration.serviceType,
                    uuid: identifier.uuid,
                    fallbackKey: registration.titleKey
                ),
                apiKeyRequirement: registration.apiKeyRequirement,
                isStream: registration.serviceClass is StreamService.Type,
                allowsMultipleInstances: registration.allowsMultipleInstances
            )
        }

        if let dynamic = dynamicRegistration(for: identifier.serviceType) {
            return QueryServiceMetadata(
                serviceType: dynamic.serviceType,
                uuid: identifier.uuid,
                title: dynamic.title,
                apiKeyRequirement: dynamic.apiKeyRequirement,
                isStream: dynamic.isStream,
                allowsMultipleInstances: dynamic.allowsMultipleInstances
            )
        }

        return nil
    }

    // MARK: Private

    private let dynamicLock = NSLock()
    private var dynamicRegistrations: [ServiceType: DynamicServiceRegistration] = [:]
    private var dynamicRegistrationOrder: [ServiceType] = []

    private let serviceRegistrations: [ServiceRegistration] = [
        .init(.appleDictionary, AppleDictionaryService.self, "service.apple_dictionary.name", apiKeyRequirement: .none),
        .init(.mDict, MDictService.self, "service.mdict.name", apiKeyRequirement: .none),
        .init(.youdao, YoudaoService.self, "service.youdao.name", apiKeyRequirement: .none),
        .init(.openAI, OpenAIService.self, "service.openai.name"),
        .init(.qianfan, QianfanService.self, "service.qianfan.name"),
        .init(.deepSeek, DeepSeekService.self, "service.deepseek.name"),
        .init(.groq, GroqService.self, "service.groq.name"),
        .init(.zhipu, ZhipuService.self, "service.zhipu.name"),
        .init(.miniMax, MiniMaxService.self, "service.minimax.name"),
        .init(.tokenHub, TokenHubService.self, "service.tokenhub.name"),
        .init(.builtInAI, BuiltInAIService.self, "service.built_in_ai.name", apiKeyRequirement: .builtIn),
        .init(.claudeCode, ClaudeCodeService.self, "service.claude_code.name", apiKeyRequirement: .agentCLI),
        .init(.codexCLI, CodexService.self, "service.codex_cli.name", apiKeyRequirement: .agentCLI),
        .init(.gitHubCopilot, GitHubCopilotService.self, "service.github_copilot.name", apiKeyRequirement: .agentCLI),
        .init(
            .antigravityCLI,
            AntigravityCLIService.self,
            "service.antigravity_cli.name",
            apiKeyRequirement: .agentCLI
        ),
        .init(.gemini, GeminiService.self, "service.gemini.name"),
        .init(.claude, ClaudeService.self, "service.claude.name"),
        .init(.ollama, OllamaService.self, "service.ollama.name", apiKeyRequirement: .none),
        .init(.polishing, PolishingService.self, "service.polishing.name", apiKeyRequirement: .builtIn),
        .init(.summary, SummaryService.self, "service.summary.name", apiKeyRequirement: .builtIn),
        .init(.explain, ExplainService.self, "service.explain.name", apiKeyRequirement: .builtIn),
        .init(.customOpenAI, CustomOpenAIService.self, "service.custom_openai.name", allowsMultipleInstances: true),
        .init(.deepL, DeepLService.self, "service.deepl.name", apiKeyRequirement: .none),
        .init(.google, GoogleService.self, "service.google.name", apiKeyRequirement: .none),
        .init(.apple, AppleService.self, "service.apple.name", apiKeyRequirement: .none),
        .init(.baidu, BaiduService.self, "service.baidu.name"),
        .init(.bing, BingService.self, "service.bing.name", apiKeyRequirement: .none),
        .init(.volcano, VolcanoService.self, "service.volcano.name"),
        .init(.niuTrans, NiuTransService.self, "service.niutrans.name", apiKeyRequirement: .builtIn),
        .init(.caiyun, CaiyunService.self, "service.caiyun.name", apiKeyRequirement: .builtIn),
        .init(.alibaba, AliService.self, "service.ali.name"),
        .init(.doubao, DoubaoService.self, "service.doubao.name"),
    ]

    private func registration(for serviceType: ServiceType) -> ServiceRegistration? {
        serviceRegistrations.first { $0.serviceType == serviceType }
    }

    private func builtInRegistration(matchingPublicID rawID: String) -> ServiceRegistration? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.lowercased().hasPrefix("plugin.") else {
            return nil
        }
        return serviceRegistrations.first {
            $0.serviceType.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    private func dynamicRegistration(for serviceType: ServiceType) -> DynamicServiceRegistration? {
        dynamicLock.withLock {
            dynamicRegistrations[serviceType]
        }
    }

    private func title(for serviceType: ServiceType, uuid: String, fallbackKey: String) -> String {
        if serviceType == .customOpenAI {
            return CustomOpenAIService.displayName(for: uuid)
        }
        return I18nHelper.shared.localizedBundle.localizedString(forKey: fallbackKey, value: nil, table: nil)
    }
}
