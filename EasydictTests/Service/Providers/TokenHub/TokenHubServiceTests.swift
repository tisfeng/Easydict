//
//  TokenHubServiceTests.swift
//  EasydictTests
//
//  Created by Jerry Zhang on 2026/10/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("TokenHubService", .serialized)
struct TokenHubServiceTests {
    @Test("exposes TokenHub configuration and factory registration")
    func serviceContractAndFactory() {
        let service = TokenHubService()
        #expect(service.serviceType() == .tokenHub)
        #expect(service.apiKeyRequirement() == .userProvided && service.isStream() && service.canFetchRemoteModels)
        #expect(service.defaultEndpoint == "https://tokenhub.tencentmaas.com/v1/chat/completions")
        #expect(service.defaultModel == "hy-mt2-lite")
        #expect(service.defaultModels == ["hy-mt2-pro", "hy-mt2-plus", "hy-mt2-lite"])
        #expect(!service.name().isEmpty)
        #expect(QueryServiceFactory.shared.service(withTypeId: ServiceType.tokenHub.rawValue) is TokenHubService)
    }

    @Test(
        "validates a TokenHub translation with configured credentials",
        .tags(.integration, .requiresLocalEnvironment)
    )
    func validatesTokenHubTranslation() async {
        let result = await TokenHubService().validate()
        #expect(
            result.error == nil,
            "TokenHub validation failed: \(result.error?.localizedDescription ?? "unknown error")"
        )
        #expect(result.translatedText?.isEmpty == false)
    }
}
