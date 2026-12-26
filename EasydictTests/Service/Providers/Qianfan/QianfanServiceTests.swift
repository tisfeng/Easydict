//
//  QianfanServiceTests.swift
//  EasydictTests
//
//  Created by Jerry on 2026/09/29.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - QianfanServiceTests

@Suite("QianfanService", .serialized)
struct QianfanServiceTests {
    @Test("service exposes Baidu Qianfan configuration and factory registration")
    func serviceContractAndFactory() {
        let service = QianfanService()
        #expect(service.serviceType() == .qianfan)
        #expect(service.apiKeyRequirement() == .userProvided && service.isStream())
        #expect(service.defaultEndpoint == "https://qianfan.baidubce.com/v2/chat/completions")
        #expect(service.remoteModelsEndpoint == "https://qianfan.baidubce.com/v2/models")
        #expect(service.defaultModel == "ernie-4.5-turbo-128k" && service.defaultModels.contains("ernie-5.1"))
        #expect(!service.name().isEmpty)
        #expect(QueryServiceFactory.shared.service(withTypeId: ServiceType.qianfan.rawValue) is QianfanService)
    }

    @Test("configured Qianfan API key validates a translation", .tags(.integration, .requiresLocalEnvironment))
    func validatesQianfanTranslation() async {
        let result = await QianfanService().validate()
        #expect(
            result.error == nil,
            "Qianfan validation failed: \(result.error?.localizedDescription ?? "unknown error")"
        )
        #expect(result.translatedText?.isEmpty == false)
    }
}
