//
//  CodexServiceTests.swift
//  EasydictTests
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexServiceTests

@Suite("CodexService", .serialized)
struct CodexServiceTests {
    @Test("exposes CLIService contract, factory registration, and reasoning tiers")
    func serviceContractAndReasoning() {
        let service = QueryServiceFactory.shared.service(withTypeId: ServiceType.codexCLI.rawValue)
        #expect(service is CodexService && service is CLIService)
        #expect(service?.serviceType() == .codexCLI && service?.apiKeyRequirement() == .agentCLI)
        #expect(!CLIReasoningEffort.fallbackEfforts.contains("minimal"))
    }

    @Test("parseModelList strips retired minimal effort and captures capabilities")
    func parseModelListContracts() {
        let pages: [[String: Any]] = [
            [
                "data": [
                    [
                        "model": "gpt-6.2-sol",
                        "displayName": "GPT-6.2 Sol",
                        "isDefault": true,
                        "inputModalities": ["text", "image"],
                        "supportedReasoningEfforts": [
                            ["reasoningEffort": "minimal"],
                            ["reasoningEffort": "low"],
                            ["reasoningEffort": "high"],
                        ],
                    ],
                    [
                        "model": "hidden-model",
                        "hidden": true,
                    ],
                    [
                        "model": "text-only",
                        "inputModalities": ["text"],
                        "supportedReasoningEfforts": [],
                    ],
                ],
            ],
        ]

        let parsed = CodexAppServer.parseModelList(from: pages)
        #expect(parsed.count == 2)
        #expect(parsed[0].id == "gpt-6.2-sol" && parsed[0].isDefault && parsed[0].supportsImages)
        #expect(parsed[0].supportedReasoningEfforts == ["low", "high"])
        #expect(parsed[1].id == "text-only" && !parsed[1].supportsImages && !parsed[1].supportsReasoning)
    }

    @Test("persisted model and effort resolve without legacy config.toml or minimal contamination")
    func modelAndEffortResolution() {
        let service = CodexService()
        let uuid = UUID().uuidString
        service.uuid = uuid
        defer {
            service.cancelSubscribers()
            Defaults.reset(service.modelKey, service.cliEffortDefaultsKey)
        }

        Defaults[service.modelKey] = "gpt-6.2-sol"
        Defaults[service.cliEffortDefaultsKey] = "minimal"
        #expect(service.model == "gpt-6.2-sol")
        #expect(service.resolvedCLIReasoningEffort == "low")

        Defaults[service.cliEffortDefaultsKey] = "high"
        #expect(service.resolvedCLIReasoningEffort == "high")

        Defaults[service.cliEffortDefaultsKey] = "unknown-tier"
        #expect(service.resolvedCLIReasoningEffort == "low")
    }
}
