//
//  ClaudeCodeServiceTests.swift
//  EasydictTests
//

import Defaults
@testable import Easydict
import Foundation
import Testing

@Suite("ClaudeCodeService", .serialized)
struct ClaudeCodeServiceTests {
    @Test("exposes CLIService contract, factory registration, and default effort resolution")
    func serviceContractAndDefaults() {
        let service = QueryServiceFactory.shared.service(withTypeId: ServiceType.claudeCode.rawValue)
        #expect(service is ClaudeCodeService && service is CLIService)
        #expect(service?.serviceType() == .claudeCode && service?.apiKeyRequirement() == .agentCLI)

        let isolated = ClaudeCodeService()
        isolated.uuid = "test-\(UUID().uuidString)"
        defer { Defaults.reset(isolated.modelKey, isolated.cliEffortDefaultsKey) }

        #expect(isolated.model.isEmpty)
        #expect(CLIReasoningEffort.resolvedEffort(saved: "", supported: CLIReasoningEffort.fallbackEfforts) == "low")
    }
}
