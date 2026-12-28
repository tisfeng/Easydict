//
//  QueryPlanTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

@MainActor
@Suite("Query service selection", .serialized, .tags(.unit))
struct QueryPlanTests {
    @Test("The combined result keeps its slot and does not trigger a second translation")
    func reuse() {
        let session = QuerySession(windowType: .none, services: [AppleService(), GoogleService()])
        let rows = session.results.rows
        for row in rows {
            let plan = QueryPlan(rows: rows, reusing: row.service)
            #expect(plan.first === rows[0])
            #expect(plan.reused === row)
            #expect(plan.requests.count == 1 && plan.requests.first !== row)
        }
    }

    @Test("A dictionary opened before the final OCR source runs once without replacing the automatic result")
    func manualExpansion() throws {
        let key = "IntelligentQueryMode-window\(QueryWindowType.none.rawValue)"
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { defaults.set(saved, forKey: key) }
        let model = QueryModel()
        model.inputText = "Das ist ein vollständiger Satz."
        model.userSourceLanguage = .german
        let services: [QueryService] = [AppleDictionaryService(), AppleService()]
        let rows = services.map { service in
            service.windowType = .none
            service.queryModel = model
            return ResultRowState(service: service, onlyService: false)
        }
        let manual = rows[0]
        let combined = rows[1]
        try #require(!manual.service.enabledAutoQuery && combined.service.enabledAutoQuery)
        manual.toggle()
        let plan = QueryPlan(rows: rows, reusing: combined.service)
        #expect(plan.first === combined)
        #expect(plan.requests.count == 1 && plan.requests.first === manual)
        manual.toggle()
        #expect(QueryPlan(rows: rows, reusing: combined.service).requests.isEmpty)
    }

    @Test("Changing inputText does not carry over a previous word's manual language override")
    func manualLanguageOverrideDoesNotLeakToNextQuery() {
        let model = QueryModel()
        let config = AppConfiguration.shared
        let previous = config.replaceNewlineWithSpace
        defer { config.replaceNewlineWithSpace = previous }
        config.replaceNewlineWithSpace = true
        model.inputText = "bonjour\nParis"
        #expect(model.queryText != model.inputText)
        model.rememberSourceLanguage(.french)
        model.detectedLanguage = .french
        #expect(!model.needDetectLanguage)

        model.inputText = "你好"
        #expect(model.queryText == "你好")
        #expect(model.needDetectLanguage)

        model.inputText = "bonjour\nParis"
        #expect(model.detectedLanguage == .french)
        #expect(!model.needDetectLanguage)
    }

    @Test("App links cannot start a query through manual service actions")
    func rejectAppLinks() throws {
        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        session.edit("  EasyDictD://unknown?text=test  ")
        #expect(!session.model.canQueryText)
        #expect(!session.results.prepareExpansion(row))
        session.results.start(row)
        #expect(!row.result.isLoading)
        session.edit("https://example.com")
        #expect(session.model.canQueryText)
    }

    @Test("Conversion follows the requested target when another window changes languages")
    func conversionTarget() throws {
        let session = QuerySession(windowType: .none, services: [AppleService()])
        let row = try #require(session.results.rows.first)
        for target in [TranslationLanguage.traditionalChinese, .simplifiedChinese] {
            session.model.userTargetLanguage = target == .traditionalChinese ? .simplifiedChinese : .traditionalChinese
            row.result.from = .english
            row.result.to = target
            row.result.translatedResults = ["电话"]
            session.results.receive(row, error: nil, text: "phone", record: false, growth: .batch)
            #expect(row.result.translatedText == (target == .traditionalChinese ? "電話" : "电话"))
        }
    }

    @Test("An earlier window cannot replace the translation of a newer language pair")
    func historyIdentity() throws {
        let saved = Defaults[.queryHistory]
        defer { Defaults[.queryHistory] = saved }
        let manager = QueryRecordManager.shared
        let old = try #require(manager.addRecord(
            queryText: "Hello", fromLanguage: .english, toLanguage: .simplifiedChinese, to: .history
        ))
        let latest = try #require(manager.addRecord(
            queryText: "Hello", fromLanguage: .english, toLanguage: .japanese, to: .history
        ))
        let result = QueryResult()
        result.queryText = "Hello"
        result.from = .english
        result.to = .japanese
        result.translatedResults = ["こんにちは"]
        manager.updateTranslatedResult(result, for: latest, in: .history)
        result.translatedResults = ["stale"]
        manager.updateTranslatedResult(result, for: old, in: .history)
        result.to = .simplifiedChinese
        result.translatedResults = ["你好"]
        manager.updateTranslatedResult(result, for: latest, in: .history)
        let records = Defaults[.queryHistory].filter { $0.queryText == "Hello" }
        #expect(records.count == 1)
        #expect(records.first?.translatedResult == "こんにちは")
    }
}
