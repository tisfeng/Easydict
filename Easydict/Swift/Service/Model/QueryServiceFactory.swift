//
//  QueryServiceFactory.swift
//  Easydict
//
//  Created by tisfeng on 2025/12/16.
//  Copyright © 2025 izual. All rights reserved.
//

import Defaults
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
///
/// This class mirrors the legacy Objective-C `EZServiceTypes` API and stays accessible from both Objective-C and Swift.
@objcMembers
final class QueryServiceFactory: NSObject {
    // MARK: Internal

    /// Shared singleton instance.
    static let shared = QueryServiceFactory()

    var allServiceTypes: [ServiceType] {
        serviceRegistrations.map(\.serviceType)
    }

    var allServiceTypeIDs: [String] {
        allServiceTypes.map(\.rawValue)
    }

    func service(withTypeId typeIdIfHave: String) -> QueryService? {
        let identifier = ServiceIdentifier(typeIdIfHave)

        guard let serviceClass = registration(for: identifier.serviceType)?.serviceClass else {
            return nil
        }

        let service = serviceClass.init()
        service.uuid = identifier.uuid
        return service
    }

    func services(fromTypes types: [String]) -> [QueryService] {
        types.compactMap { service(withTypeId: $0) }
    }

    func isStreamService(typeIdIfHave: String) -> Bool {
        guard let serviceClass = registration(for: ServiceIdentifier(typeIdIfHave).serviceType)?.serviceClass else {
            return false
        }
        return serviceClass is StreamService.Type
    }

    func metadata(withTypeId typeIdIfHave: String) -> QueryServiceMetadata? {
        let identifier = ServiceIdentifier(typeIdIfHave)
        guard let registration = registration(for: identifier.serviceType) else { return nil }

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

    // MARK: Private

    private let serviceRegistrations: [ServiceRegistration] = [
        .init(.appleDictionary, AppleDictionary.self, "apple_dictionary", apiKeyRequirement: .none),
        .init(.mDict, MDictService.self, "service.mdict.name", apiKeyRequirement: .none),
        .init(.youdao, YoudaoService.self, "youdao_dict", apiKeyRequirement: .none),
        .init(.openAI, OpenAIService.self, "openai_translate"),
        .init(.qianfan, QianfanService.self, "service.qianfan.name"),
        .init(.qwenMT, QwenMTService.self, "service.qwen_mt.name"),
        .init(.deepSeek, DeepSeekService.self, "deepseek_translate"),
        .init(.groq, GroqService.self, "groq_translate"),
        .init(.zhipu, ZhipuService.self, "zhipu_translate"),
        .init(.miniMax, MiniMaxService.self, "minimax_translate"),
        .init(.tokenHub, TokenHubService.self, "tokenhub_translate"),
        .init(.builtInAI, BuiltInAIService.self, "built_in_ai", apiKeyRequirement: .builtIn),
        .init(.claudeCode, ClaudeCodeService.self, "service.claude_code.name", apiKeyRequirement: .agentCLI),
        .init(.codexCLI, CodexService.self, "service.codex_cli.name", apiKeyRequirement: .agentCLI),
        .init(.gitHubCopilot, GitHubCopilotService.self, "service.github_copilot.name", apiKeyRequirement: .agentCLI),
        .init(
            .antigravityCLI,
            AntigravityCLIService.self,
            "service.antigravity_cli.name",
            apiKeyRequirement: .agentCLI
        ),
        .init(.gemini, GeminiService.self, "gemini_translate"),
        .init(.claude, ClaudeService.self, "claude_translate"),
        .init(.ollama, OllamaService.self, "ollama_translate", apiKeyRequirement: .none),
        .init(.polishing, PolishingService.self, "polishing_service", apiKeyRequirement: .builtIn),
        .init(.summary, SummaryService.self, "summary_service", apiKeyRequirement: .builtIn),
        .init(.explain, ExplainService.self, "explain_service", apiKeyRequirement: .builtIn),
        .init(.customOpenAI, CustomOpenAIService.self, "custom_openai", allowsMultipleInstances: true),
        .init(.deepL, DeepLService.self, "deepL_translate", apiKeyRequirement: .none),
        .init(.google, GoogleService.self, "google_translate", apiKeyRequirement: .none),
        .init(.apple, AppleService.self, "apple_translate", apiKeyRequirement: .none),
        .init(.baidu, BaiduService.self, "baidu_translate"),
        .init(.bing, BingService.self, "bing_translate", apiKeyRequirement: .none),
        .init(.volcano, VolcanoService.self, "volcano_translate"),
        .init(.niuTrans, NiuTransService.self, "niuTrans_translate", apiKeyRequirement: .builtIn),
        .init(.caiyun, CaiyunService.self, "caiyun_translate", apiKeyRequirement: .builtIn),
        .init(.alibaba, AliService.self, "ali_translate"),
        .init(.doubao, DoubaoService.self, "doubao_translate"),
    ]

    private func registration(for serviceType: ServiceType) -> ServiceRegistration? {
        serviceRegistrations.first { $0.serviceType == serviceType }
    }

    private func title(for serviceType: ServiceType, uuid: String, fallbackKey: String) -> String {
        if serviceType == .customOpenAI {
            let nameKey = serivceConfigurationKey(
                .name,
                serviceType: serviceType,
                id: uuid,
                defaultValue: ""
            )
            let customName = Defaults[nameKey]
            if !customName.isEmpty {
                return customName
            }
        }
        return NSLocalizedString(fallbackKey, comment: "")
    }
}
