//
//  HTTPTranslationAccessTests.swift
//  EasydictTests
//
//  Created by choykarl on 2026/12/19.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
@testable import Easydict
import Foundation
import Testing
import Vapor

// MARK: - HTTPTranslationAccessTests

@Suite("HTTP translation access")
@MainActor
struct HTTPTranslationAccessTests {
    // MARK: Internal

    @Test("Only granted CLI services on a listening server keep their runtimes active")
    func activeCLIServices() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        let types: Set<ServiceType> = [.codexCLI, .claudeCode, .gitHubCopilot, .antigravityCLI]
        let listening = CurrentValueSubject<Bool, Never>(false)
        var updates: [Set<ServiceType>] = []
        let observation = access.activeCLIServiceTypes(listening: listening).sink { updates.append($0) }
        defer { observation.cancel() }

        access.addServices(types.map(\.rawValue) + ["Google"])
        for type in types {
            access.setAllowed(true, for: type.rawValue)
        }
        #expect(updates == [[]])
        listening.send(true)
        access.setAllowed(true, for: "Google")
        #expect(updates == [[], types])
        access.setAllowed(false, for: "CodexCLI")
        #expect(updates.last == types.subtracting([.codexCLI]))
        access.removeService("ClaudeCode")
        listening.send(false)
        listening.send(true)
        let remaining: Set<ServiceType> = [.gitHubCopilot, .antigravityCLI]
        #expect(updates.suffix(3) == [remaining, [], remaining])
    }

    @Test("The server switch never adds or authorizes services", arguments: [nil, false, true] as [Bool?])
    func migration(enabled: Bool?) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(enabled, forKey: "enableHTTPServer")
        let saved = ["CustomOpenAI#one", "CustomOpenAI#two", "CustomOpenAI#one"]
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: saved)
        #expect(access.serviceIDs == QueryServiceFactory.shared.allServiceTypeIDs + saved.prefix(2))
        #expect(access.addedServiceIDs.isEmpty)
        #expect(access.allowedServiceIDs.isEmpty)
        #expect(!access.needsReset)

        defaults.set(true, forKey: "enableHTTPServer")
        let restarted = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: saved)
        #expect(restarted.addedServiceIDs.isEmpty)
        #expect(restarted.allowedServiceIDs.isEmpty)
    }

    @Test("Legacy grants never populate the manual service list", arguments: [
        #"{"version":1,"allowedServiceIDs":[]}"#,
        #"{"version":1,"allowedServiceIDs":["CodexCLI"],"needsReview":false}"#,
        #"{"version":1,"allowedServiceIDs":["CodexCLI"],"needsReview":true}"#,
        #"{"version":2,"addedServiceIDs":["CodexCLI"],"allowedServiceIDs":["CodexCLI"],"needsReview":true}"#,
    ])
    func legacyGrants(record: String) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "enableHTTPServer")
        defaults.set(Data(record.utf8), forKey: "httpTranslationAccess")
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(access.addedServiceIDs.isEmpty)
        #expect(access.allowedServiceIDs.isEmpty)
        #expect(!access.needsReset)

        access.addServices(["CodexCLI"])
        #expect(access.allowedServiceIDs.isEmpty)
        access.setAllowed(true, for: "CodexCLI")
        let restarted = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(restarted.addedServiceIDs == ["CodexCLI"])
        #expect(restarted.allowedServiceIDs == ["CodexCLI"])
        restarted.removeService("CodexCLI")
        let cleared = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(cleared.addedServiceIDs.isEmpty)
        #expect(cleared.allowedServiceIDs.isEmpty)
    }

    @Test("MDict exports entry text without the WebView shell or executable content")
    func mDictText() {
        let html = """
        <html><body><details open><summary>Dictionary</summary>
        <div class="mdict-entry"><style>hidden</style><b>fruit</b> &amp; trees<script>ignored()</script></div>
        </details><details><summary>Other</summary><div class="mdict-entry">果园</div></details></body></html>
        """
        #expect(LocalAPIService.dictionaryText(html, entriesOnly: true) == "fruit & trees 果园")
        #expect(LocalAPIService.dictionaryText(html, entriesOnly: false) == "Dictionary fruit & trees Other 果园")
        let image = #"<body><summary>Title</summary><div class="mdict-entry"><img src="a.png"></div></body>"#
        #expect(LocalAPIService.dictionaryText(image, entriesOnly: true) == nil)
        #expect(LocalAPIService.dictionaryText("", entriesOnly: true) == nil)
    }

    @Test("Removing unreviewed grants preserves manually added disabled services")
    func mixedMembership() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let record = """
        {"version":2,"addedServiceIDs":["CodexCLI","BuiltInAI"],"allowedServiceIDs":["CodexCLI"],"needsReview":true}
        """
        defaults.set(Data(record.utf8), forKey: "httpTranslationAccess")
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(access.addedServiceIDs == ["BuiltInAI"])
        #expect(access.allowedServiceIDs.isEmpty)
        let restarted = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(restarted.addedServiceIDs == ["BuiltInAI"])
        #expect(restarted.allowedServiceIDs.isEmpty)
    }

    @Test("Membership survives disabling, but removal and re-adding never restore a grant")
    func membership() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        access.setAllowed(true, for: "CodexCLI")
        access.addServices(["CodexCLI", "Unknown", "BuiltInAI", "CodexCLI"])
        access.addServices(["BuiltInAI"])
        #expect(access.allowedServiceIDs.isEmpty)
        access.setAllowed(true, for: "CodexCLI")
        access.setAllowed(true, for: "BuiltInAI")
        access.setAllowed(false, for: "BuiltInAI")
        let restarted = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        #expect(restarted.addedServiceIDs == ["CodexCLI", "BuiltInAI"])
        #expect(restarted.allowedServiceIDs == ["CodexCLI"])
        restarted.removeService("CodexCLI")
        restarted.addServices(["CodexCLI"])
        #expect(restarted.addedServiceIDs == ["BuiltInAI", "CodexCLI"])
        #expect(restarted.allowedServiceIDs.isEmpty)
    }

    @Test("Last reference revokes a custom grant and newly added IDs stay disabled")
    func instances() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = "CustomOpenAI#one"
        let second = "CustomOpenAI#two"
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [first, first])
        access.addServices([first, "CustomOpenAI"])
        access.setAllowed(true, for: first)
        access.refresh(savedIDs: [first, second])
        #expect(access.allowedServiceIDs == [first])
        access.setAllowed(true, for: "CustomOpenAI")
        access.refresh(savedIDs: [second])
        access.refresh(savedIDs: [second, first])
        #expect(access.allowedServiceIDs == ["CustomOpenAI"])
        #expect(access.addedServiceIDs == ["CustomOpenAI"])
        access.addServices([second])
        access.setAllowed(true, for: second)
        let restarted = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [first])
        #expect(restarted.allowedServiceIDs == ["CustomOpenAI"])
        let restored = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [first, second])
        #expect(restored.addedServiceIDs == ["CustomOpenAI"])
        #expect(restored.allowedServiceIDs == ["CustomOpenAI"])
    }

    @Test("Invalid and future records fail closed and survive catalog changes", arguments: [
        "broken", #"{"version":3,"addedServiceIDs":[],"allowedServiceIDs":[]}"#,
        #"{"version":2,"allowedServiceIDs":["CodexCLI"]}"#,
    ])
    func invalidRecord(record: String) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "enableHTTPServer")
        let data = Data(record.utf8)
        defaults.set(data, forKey: "httpTranslationAccess")
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        access.addServices(["CodexCLI"])
        access.setAllowed(true, for: "CodexCLI")
        #expect(access.addedServiceIDs.isEmpty)
        access.refresh(savedIDs: ["CustomOpenAI#new"])
        #expect(access.needsReset)
        #expect(access.allowedServiceIDs.isEmpty)
        #expect(defaults.data(forKey: "httpTranslationAccess") == data)
        access.resetInvalidRecord()
        #expect(!access.needsReset)
        #expect(access.allowedServiceIDs.isEmpty)
    }

    @Test("Both endpoints validate full IDs and deny before creating a translation", arguments: [
        "/translate", "/streamTranslate",
    ])
    func authorization(path: String) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "enableHTTPServer")
        let invalid = ["Unknown", "CodexCLI#", "CodexCLI#x", "CustomOpenAI#", "CustomOpenAI#a#b"]
        let instance = "CustomOpenAI#one"
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: invalid + [instance])
        access.addServices(["CodexCLI"])
        let app = try await Application.make(.testing)
        do {
            try routes(app, access: access)
            for id in invalid + ["CustomOpenAI#missing"] {
                let response = try await post(id, path: path, app: app)
                #expect(response.status == .badRequest)
            }
            for id in ["BuiltInAI", "CodexCLI", "MDict", "CustomOpenAI", instance] {
                let response = try await post(id, path: path, app: app)
                try checkDenied(response, serviceType: id)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test(
        "JSON and SSE resolve automatic targets and preserve explicit regions",
        arguments: ["auto", "", "Auto", "pt-BR"]
    )
    func targetLanguage(code: String) async {
        let request = TranslationRequest(
            text: "I drink water every day.",
            sourceLanguage: "en-US",
            targetLanguage: code,
            serviceType: "BuiltInAI",
            recordVocabulary: false
        )
        let target = code == "pt-BR" ? TranslationLanguage.brazilianPortuguese : LanguagePreferences
            .target(for: .english)
        let expected = LanguageProbe.Pair(from: .english, to: target)

        await #expect(throws: expected) {
            _ = try await LocalAPIService.shared.translate(request: request, service: LanguageProbe())
        }
        await #expect(throws: expected) {
            _ = try await LocalAPIService.shared.startStreamTranslate(request: request, service: LanguageProbe())
        }
    }

    @Test("Running server checks each new grant before JSON or SSE", .tags(.requiresLocalEnvironment))
    func liveRevocation() async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let access = HTTPTranslationAccess(defaults: defaults, domain: domain, savedIDs: [])
        let app = try await Application.make(.testing)
        do {
            try routes(app, access: access)
            for path in ["/translate", "/streamTranslate"] {
                let id = "BuiltInAI"
                try await checkDenied(post(id, path: path, app: app), serviceType: id)
                access.addServices([id])
                try await checkDenied(post(id, path: path, app: app), serviceType: id)
                access.setAllowed(true, for: id)
                let response = try await post(id, path: path, app: app)
                try #require(response.status == .ok)
                if path == "/translate" {
                    let result = try response.content.decode(TranslationResponse.self)
                    #expect(result.translatedText.contains("鼻"))
                } else {
                    let bytes = try await response.body.collect(on: app.eventLoopGroup.next()).get()
                    let buffer = try #require(bytes)
                    let text = try #require(String(bytes: buffer.readableBytesView, encoding: .utf8))
                    #expect(text.contains("data: "))
                    #expect(text.contains("鼻"))
                }
                access.setAllowed(false, for: id)
                try await checkDenied(post(id, path: path, app: app), serviceType: id)
                access.setAllowed(true, for: id)
                access.removeService(id)
                try await checkDenied(post(id, path: path, app: app), serviceType: id)
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test("Examples encode public fields and quote service IDs for the shell")
    func examples() throws {
        let address = "http://127.0.0.1:18080"
        for serviceID in ["AppleDictionary", "MDict"] {
            let example = HTTPTranslationExample(address: address, serviceID: serviceID, isStream: false)
            let lookup = try JSONDecoder().decode(TranslationRequest.self, from: Data(example.json.utf8))
            #expect(lookup.serviceType == serviceID)
            #expect(lookup.text == "orchard")
            #expect(lookup.queryType == .dictionary)
            #expect(!lookup.recordVocabulary)
            #expect(lookup.context == nil)
            #expect(example.curl(stream: false).contains("--data-raw '\(example.json)'"))
        }

        for serviceID in ["Apple", "Youdao", "Baidu", "Google", "Bing"] {
            let example = HTTPTranslationExample(address: address, serviceID: serviceID, isStream: false)
            let translation = try JSONDecoder().decode(TranslationRequest.self, from: Data(example.json.utf8))
            #expect(translation.text == "They have long trunks.")
            #expect(translation.queryType == .translation)
        }

        let id = "CustomOpenAI#it's-a-test"
        let example = HTTPTranslationExample(address: address, serviceID: id, isStream: true)
        let body = try JSONDecoder().decode(TranslationRequest.self, from: Data(example.json.utf8))
        #expect(body.serviceType == id)
        #expect(body.queryType.rawValue == 1)
        #expect(body.recordVocabulary == false)
        #expect(body.context == "We are watching elephants.")
        #expect(example.curl(stream: false).contains("'http://127.0.0.1:18080/translate'"))
        #expect(example.curl(stream: true).contains("curl -N -sS 'http://127.0.0.1:18080/streamTranslate'"))
        #expect(example.curl(stream: true).contains("it'\\''s-a-test"))
    }

    // MARK: Private

    private struct ErrorBody: Decodable {
        let error: Bool
        let reason: String
        let serviceType: String
        let message: String
    }

    private func post(_ id: String, path: String, app: Application) async throws -> Response {
        let request = Request(application: app, method: .POST, url: URI(string: path), on: app.eventLoopGroup.next())
        try request.content.encode(TranslationRequest(
            text: "They have long trunks.", sourceLanguage: "en", targetLanguage: "zh-Hans",
            serviceType: id, queryType: .translation, recordVocabulary: false, context: "We are watching elephants."
        ))
        return try await app.responder.respond(to: request).get()
    }

    private func checkDenied(_ response: Response, serviceType: String) throws {
        #expect(response.status == .forbidden)
        #expect(response.headers.contentType?.subType == "json")
        let body = try response.content.decode(ErrorBody.self)
        #expect(body.error)
        #expect(body.reason == "http_service_disabled")
        #expect(body.serviceType == serviceType)
        #expect(body.message == "HTTP access is disabled for \(serviceType). Enable it in Settings > Services > HTTP.")
    }
}

// MARK: - LanguageProbe

/// Stop both adapters at the provider boundary, before any network request.
private final class LanguageProbe: StreamService {
    struct Pair: Error, Equatable {
        let from: TranslationLanguage
        let to: TranslationLanguage
    }

    override func serviceType() -> ServiceType { .builtInAI }

    override func prehandleQueryText(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> (Bool, QueryResult) {
        throw Pair(from: from, to: to)
    }
}
