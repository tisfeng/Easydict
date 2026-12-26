//
//  QueryUsageStoreTests.swift
//  EasydictTests
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - QueryUsageStoreTests

@Suite("Query usage", .tags(.unit))
final class QueryUsageStoreTests {
    // MARK: Lifecycle

    init() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        self.name = name
        self.defaults = defaults
        self.store = QueryUsageStore(userDefaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }

    // MARK: Internal

    @Test("Persists first launch and counts distinct active days across the rolling window")
    func rollingWindow() throws {
        let formatter = ISO8601DateFormatter()
        let start = try #require(formatter.date(from: "2026-03-01T12:34:56Z"))
        let calendar = Calendar.current
        let second = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let latest = try #require(calendar.date(byAdding: .day, value: 30, to: start))
        store.recordLaunch(isFirstLaunch: true, version: "1.0", at: start)
        #expect(store.snapshot(at: start).lastQueryTime == nil)
        store.increaseQueryCount("词", at: start)
        store.increaseQueryCount("one", at: second)
        store.increaseQueryCount("two", at: second)

        let reopened = QueryUsageStore(userDefaults: defaults)
        reopened.recordLaunch(isFirstLaunch: false, version: "2.0", at: latest)
        reopened.increaseQueryCount("three", at: latest)
        let usage = reopened.snapshot(at: latest)
        #expect(usage.firstLaunchTime.flatMap(formatter.date(from:)) == start)
        #expect(usage.firstLaunchVersion == "1.0")
        #expect(usage.lastQueryTime.flatMap(formatter.date(from:)) == latest)
        #expect(usage.usageDays == 31)
        #expect(usage.activeDays == 3)
        #expect(usage.queryCharacterCount == 12)
        #expect(usage.last30Days.activeDays == 2)
        #expect(usage.last30Days.queryCount == 3)
        let later = try #require(calendar.date(byAdding: .day, value: 30, to: latest))
        #expect(reopened.snapshot(at: later).last30Days.queryCount == 0)
    }

    @Test("A local date rollback does not erase queries or count an active day twice")
    func dateRollback() throws {
        let today = Date()
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: today))
        store.recordLaunch(isFirstLaunch: true, version: "1.0", at: yesterday)
        store.increaseQueryCount("one", at: today)
        store.increaseQueryCount("two", at: yesterday)
        #expect(store.snapshot(at: yesterday).last30Days.queryCount == 1)
        store.increaseQueryCount("three", at: today)
        let usage = store.snapshot(at: today)
        #expect(usage.activeDays == 2)
        #expect(usage.last30Days.queryCount == 3)
    }

    @Test("Upgrading preserves lifetime totals without inflating frequency")
    func upgrade() throws {
        store.queryCount = 5200
        let start = Date()
        store.recordLaunch(isFirstLaunch: false, version: "2.0", at: start)
        store.increaseQueryCount("hello", at: start)
        let next = try #require(Calendar.current.date(byAdding: .day, value: 1, to: start))
        store.recordLaunch(isFirstLaunch: false, version: "2.1", at: next)
        let usage = store.snapshot(at: next)
        #expect(usage.firstLaunchTime == nil)
        #expect(usage.firstLaunchVersion == nil)
        #expect(usage.usageDays == nil)
        #expect(usage.queryCount == 5201)
        #expect(usage.queriesSinceTracking == 1)
        #expect(usage.averageQueriesPerDay == 0.5)
        #expect(usage.averageQueriesPerActiveDay == 1)
    }

    // MARK: Private

    private let name: String
    private let defaults: UserDefaults
    private let store: QueryUsageStore
}
