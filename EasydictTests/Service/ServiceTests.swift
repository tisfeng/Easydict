//
//  ServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/12/20.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing
import Vapor

// MARK: - ServiceTests

/// Integration tests that verify each registered service can translate a sample input.
@Suite("Service Translation Validation", .tags(.integration))
struct ServiceTests {
    // MARK: Internal

    @Test("Validate translation services without local setup")
    func testServicesWithoutLocalSetup() async throws {
        try await validateServices(requiringLocalEnvironment: false)
    }

    @Test("Validate translation services that require local setup", .tags(.requiresLocalEnvironment))
    func testServicesRequiringLocalEnvironment() async throws {
        try await validateServices(requiringLocalEnvironment: true)
    }

    @Test("POST /translate returns a complete built-in AI translation as JSON", .tags(.requiresLocalEnvironment))
    func builtInAITranslationOverHTTP() async throws {
        let app = try await Application.make(.testing)
        do {
            try routes(app)
            let request = Request(application: app, method: .POST, url: "/translate", on: app.eventLoopGroup.next())
            try request.content.encode(TranslationRequest(
                text: "The train leaves Paris and arrives in London.",
                sourceLanguage: "en",
                targetLanguage: "zh-Hans",
                serviceType: "BuiltInAI",
                queryType: .translation,
                recordVocabulary: false
            ))
            let response = try await app.responder.respond(to: request).get()
            try #require(response.status == .ok)
            let translation = try response.content.decode(TranslationResponse.self)
            #expect(translation.sourceLanguage == "en")
            #expect(translation.translatedText.contains("巴黎"))
            #expect(translation.translatedText.contains("伦敦"))
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    // MARK: Private

    private func validateServices(requiringLocalEnvironment: Bool) async throws {
        let factory = QueryServiceFactory.shared
        let serviceTypes = factory.allServiceTypes.filter { serviceType in
            switch serviceType {
            case .apple, .appleDictionary, .mDict, .ollama:
                return requiringLocalEnvironment
            default:
                let apiKeyRequirement = factory.metadata(withTypeId: serviceType.rawValue)?.apiKeyRequirement
                return (apiKeyRequirement != ServiceAPIKeyRequirement.none) == requiringLocalEnvironment
            }
        }
        #expect(!serviceTypes.isEmpty, "QueryServiceFactory returned no matching services.")
        for serviceType in serviceTypes {
            try await validate(serviceType: serviceType, factory: factory)
        }
    }

    private func validate(serviceType: ServiceType, factory: QueryServiceFactory) async throws {
        let service = try #require(factory.service(withTypeId: serviceType.rawValue))
        let result = await validationResult(for: service)
        if let error = result.error {
            Issue.record("Service [\(serviceType.rawValue)] failed validation: \(error.localizedDescription)")
            return
        }
        func hasText(_ text: String?) -> Bool { text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }

        switch serviceType {
        case .appleDictionary, .mDict:
            #expect(hasText(result.htmlString), "Dictionary [\(serviceType.rawValue)] returned no entry")
        case .youdao:
            let meanings = result.wordResult?.parts?.flatMap(\.means) ?? []
            #expect(
                hasText(result.translatedText) || meanings.contains { hasText($0) },
                "Service [\(serviceType.rawValue)] returned no output"
            )
        default:
            #expect(hasText(result.translatedText), "Service [\(serviceType.rawValue)] returned no translation")
        }
    }

    private func validationResult(for service: QueryService) async -> QueryResult {
        guard service is AppleDictionary else { return await service.validate() }
        let currentResult = service.resetServiceResult()
        do {
            return try await service.translate("good", from: .english, to: .english)
        } catch {
            let result = service.result ?? currentResult
            if result.error == nil { result.error = QueryError.queryError(from: error) }
            return result
        }
    }
}
