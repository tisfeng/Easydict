//
//  QueryRecordManagerTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - QueryRecordManagerTests

@Suite("Query Record Manager", .tags(.unit))
struct QueryRecordManagerTests {
    // MARK: Internal

    @Test("Migrates legacy localAutoSave true once when enableQueryRecords is unset")
    func migratesLegacyTruePreference() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: legacyKey)

        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded(
            userDefaults: defaults,
            domainName: suiteName
        )

        #expect(defaults.bool(forKey: newKey) == true)
        #expect(defaults.bool(forKey: legacyKey) == true)
    }

    @Test("Keeps enableQueryRecords disabled when legacy localAutoSave is false or unset")
    func keepsDisabledWhenLegacyFalseOrUnset() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded(
            userDefaults: defaults,
            domainName: suiteName
        )
        #expect(defaults.persistentDomain(forName: suiteName)?[newKey] as? Bool == false)

        // Changing the legacy key after initial migration must not flip the persisted choice.
        defaults.set(true, forKey: legacyKey)
        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded(
            userDefaults: defaults,
            domainName: suiteName
        )
        #expect(defaults.bool(forKey: newKey) == false)

        // Fresh suite with legacy false also persists false once.
        let (defaultsWithFalse, suiteNameWithFalse) = try makeIsolatedDefaults()
        defer { defaultsWithFalse.removePersistentDomain(forName: suiteNameWithFalse) }
        defaultsWithFalse.set(false, forKey: legacyKey)
        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded(
            userDefaults: defaultsWithFalse,
            domainName: suiteNameWithFalse
        )
        #expect(defaultsWithFalse.persistentDomain(forName: suiteNameWithFalse)?[newKey] as? Bool == false)
    }

    @Test("Does not overwrite an explicit enableQueryRecords preference during migration")
    func preservesExplicitNewPreference() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: legacyKey)
        defaults.set(false, forKey: newKey)

        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded(
            userDefaults: defaults,
            domainName: suiteName
        )

        #expect(defaults.bool(forKey: newKey) == false)
    }

    // MARK: Private

    private let legacyKey = "EZConfiguration_kLocalAutoSave"
    private let newKey = "EZConfiguration_kEnableQueryRecords"

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "com.izual.Easydict.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }
}
