//
//  QueryPlanTests.swift
//  EasydictTests
//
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
        let services: [QueryService] = [AppleDictionary(), AppleService()]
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
        let config = MyConfiguration.shared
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
        manager.updateTranslatedResult("こんにちは", for: latest, in: .history)
        manager.updateTranslatedResult("你好", for: old, in: .history)
        let records = Defaults[.queryHistory].filter { $0.queryText == "Hello" }
        #expect(records.count == 1)
        #expect(records.first?.translatedResult == "こんにちは")
    }

    @Test("Window fitting keeps the title bar within the visible display bounds")
    func windowGeometryClampsTopEdge() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let aboveTop = CGRect(x: 100, y: 850, width: 400, height: 300)
        let fitted = QueryWindowGeometry.fitting(aboveTop, in: visible)
        #expect(fitted.maxY <= visible.maxY)
        #expect(fitted.origin.y == 600)
        #expect(fitted.minY >= visible.minY)
    }
}
