//
//  QueryUsageStore.swift
//  Easydict
//  Created by tisfeng on 2026/11/18.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - QueryUsageStore

/// Persists query counts and per-service usage in the existing defaults format.
final class QueryUsageStore {
    // MARK: Lifecycle

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    // MARK: Internal

    static let shared = QueryUsageStore(userDefaults: .standard)

    /// Total query character count.
    var queryCharacterCount: Int {
        get { userDefaults.integer(forKey: Constants.queryCharacterCountKey) }
        set { userDefaults.set(newValue, forKey: Constants.queryCharacterCountKey) }
    }

    /// Total query count.
    var queryCount: Int {
        get { userDefaults.integer(forKey: Constants.queryCountKey) }
        set { userDefaults.set(newValue, forKey: Constants.queryCountKey) }
    }

    /// Establish a baseline once, without treating an upgrade as a first launch.
    func recordLaunch(isFirstLaunch: Bool, version: String?, at date: Date = Date()) {
        guard trackingStart == nil else { return }
        userDefaults.set(queryCount, forKey: Constants.initialCount)
        if isFirstLaunch, queryCount == 0 {
            userDefaults.set(date, forKey: Constants.firstLaunch)
            userDefaults.set(version, forKey: Constants.firstVersion)
        }
        userDefaults.set(date, forKey: Constants.trackingStart)
    }

    /// Increases total query counts using the provided query text length.
    /// - Parameter queryText: Text used for the query.
    func increaseQueryCount(_ queryText: String, at date: Date = Date()) {
        let currentCount = queryCount
        let currentLevel = queryLevel(for: currentCount)
        let newCount = currentCount + 1
        let newLevel = queryLevel(for: newCount)

        if currentCount == 0 || newLevel != currentLevel {
            let levelTitle = queryLevelTitle(newLevel)
            logInfo("new level: \(levelTitle)")

            let dict: [String: String] = [
                "count": "\(newCount)",
                "level": "\(newLevel)",
                "title": levelTitle,
            ]
            AnalyticsService.logEvent(withName: "query_count", parameters: dict)
        }

        queryCount = newCount
        queryCharacterCount += queryText.count

        let today = dayNumber(date)
        // Keep later days if a time zone change moves the local date backwards.
        var counts = dailyCounts(in: (today - 29) ... Int.max)
        let key = String(today)
        if counts[key] == nil {
            userDefaults.set(activeDays + 1, forKey: Constants.activeDays)
        }
        counts[key, default: 0] += 1
        userDefaults.set(counts, forKey: Constants.dailyCounts)
        userDefaults.set(date, forKey: Constants.lastQuery)
    }

    /// Updates per-service query statistics.
    /// - Parameter service: Service being queried.
    func increaseQueryService(_ service: QueryService) {
        let serviceType = service.serviceType()
        let record = record(with: serviceType)
        let queryLength = service.queryModel.queryText.count
        record.queryCount += 1
        record.queryCharacterCount += queryLength
        setQueryServiceRecord(record, serviceType: serviceType)

        AnalyticsService.logQueryService(service)
    }

    /// Checks whether a service has free quota left for the current user.
    /// - Parameter service: Service being queried.
    /// - Returns: `true` when the free quota is not exceeded.
    func hasFreeQuotaLeft(_ service: QueryService) -> Bool {
        let record = record(with: service.serviceType())
        let totalFreeCharacters = Double(service.totalFreeQueryCharacterCount()) * 0.9 /
            Double(Constants.totalUserCount)
        return Double(record.queryCharacterCount) < totalFreeCharacters
    }

    func isNewUser() -> Bool {
        queryCount < 100
    }

    // MARK: Private

    private let userDefaults: UserDefaults

    /// Raw dictionary backing service query statistics.
    private var queryServiceRecordDict: [String: [String: Any]] {
        get {
            userDefaults.dictionary(forKey: Constants.queryServiceRecordKey) as? [String: [String: Any]] ?? [:]
        }
        set {
            userDefaults.set(newValue, forKey: Constants.queryServiceRecordKey)
        }
    }

    /// Reads or creates a per-service query usage record.
    /// - Parameter serviceType: Service type to query.
    /// - Returns: Usage record with counts.
    private func record(with serviceType: ServiceType) -> QueryServiceRecord {
        let dict = queryServiceRecordDict
        if let recordDict = dict[serviceType.rawValue],
           let queryCount = (recordDict["queryCount"] as? NSNumber)?.intValue ?? recordDict["queryCount"] as? Int,
           let queryCharacterCount = (recordDict["queryCharacterCount"] as? NSNumber)?
               .intValue ?? recordDict["queryCharacterCount"] as? Int {
            return QueryServiceRecord(
                serviceType: serviceType,
                queryCount: queryCount,
                queryCharacterCount: queryCharacterCount
            )
        }

        let record = QueryServiceRecord(serviceType: serviceType, queryCount: 0, queryCharacterCount: 0)
        setQueryServiceRecord(record, serviceType: serviceType)
        return record
    }

    /// Persists a per-service query usage record.
    /// - Parameters:
    ///   - record: Usage record to store.
    ///   - serviceType: Associated service type.
    private func setQueryServiceRecord(_ record: QueryServiceRecord, serviceType: ServiceType) {
        var dict = queryServiceRecordDict
        dict[serviceType.rawValue] = [
            "serviceType": record.serviceType.rawValue,
            "queryCount": record.queryCount,
            "queryCharacterCount": record.queryCharacterCount,
        ]
        queryServiceRecordDict = dict
    }

    /// Calculates a query level bucket for a count.
    /// - Parameter count: Total query count.
    /// - Returns: Level index.
    private func queryLevel(for count: Int) -> Int {
        switch count {
        case ..<10: return 1
        case ..<100: return 2
        case ..<500: return 3
        case ..<2000: return 4
        case ..<5000: return 5
        case ..<10000: return 6
        case ..<20000: return 7
        case ..<50000: return 8
        case ..<100000: return 9
        default: return 10
        }
    }

    /// Returns the title used in query count logs and analytics.
    private func queryLevelTitle(_ level: Int) -> String {
        let titles = ["黑铁", "青铜", "白银", "黄金", "铂金", "钻石", "大师", "宗师", "王者", "传奇"]
        let clampedLevel = max(1, min(level, titles.count))
        return titles[clampedLevel - 1]
    }
}

// MARK: - Usage diagnostics

extension QueryUsageStore {
    struct Snapshot: Encodable {
        struct Recent: Encodable {
            let activeDays: Int
            let queryCount: Int
        }

        let firstLaunchTime: String?
        let firstLaunchVersion: String?
        let lastQueryTime: String?
        let trackingStartDate: String
        let usageDays: Int?
        let activeDays: Int
        let queriesSinceTracking: Int
        let queryCount: Int
        let queryCharacterCount: Int
        let queryLevel: String
        let averageQueriesPerDay: Double
        let averageQueriesPerActiveDay: Double
        let last30Days: Recent
    }

    /// Frequency uses only queries observed since tracking began, including today's partial day.
    func snapshot(at date: Date = Date()) -> Snapshot {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let firstLaunch = userDefaults.object(forKey: Constants.firstLaunch) as? Date
        let lastQuery = userDefaults.object(forKey: Constants.lastQuery) as? Date
        let start = trackingStart ?? date
        let today = dayNumber(date)
        let days = max(1, today - dayNumber(start) + 1)
        let total = queryCount
        let tracked = max(0, total - userDefaults.integer(forKey: Constants.initialCount))
        let recent = dailyCounts(in: (today - 29) ... today)
        let active = activeDays
        return Snapshot(
            firstLaunchTime: firstLaunch.map(formatter.string(from:)),
            firstLaunchVersion: userDefaults.string(forKey: Constants.firstVersion),
            lastQueryTime: lastQuery.map(formatter.string(from:)),
            trackingStartDate: formatter.string(from: start),
            usageDays: firstLaunch == nil ? nil : days,
            activeDays: active,
            queriesSinceTracking: tracked,
            queryCount: total,
            queryCharacterCount: queryCharacterCount,
            queryLevel: queryLevelTitle(queryLevel(for: total)),
            averageQueriesPerDay: Double(tracked) / Double(days),
            averageQueriesPerActiveDay: Double(tracked) / Double(max(1, active)),
            last30Days: .init(activeDays: recent.count, queryCount: recent.values.reduce(0, +))
        )
    }

    private var trackingStart: Date? {
        userDefaults.object(forKey: Constants.trackingStart) as? Date
    }

    private var activeDays: Int {
        userDefaults.integer(forKey: Constants.activeDays)
    }

    /// Use local calendar days so daylight saving transitions do not change the window.
    private func dayNumber(_ date: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.ordinality(of: .day, in: .era, for: date) ?? 0
    }

    private func dailyCounts(in range: ClosedRange<Int>) -> [String: Int] {
        let counts = userDefaults.dictionary(forKey: Constants.dailyCounts) as? [String: Int] ?? [:]
        return counts.filter { key, _ in
            guard let day = Int(key) else { return false }
            return range.contains(day)
        }
    }
}

// MARK: - Constants

private enum Constants {
    static let trackingStart = "usage.trackingStart"
    static let initialCount = "usage.initialCount"
    static let firstLaunch = "usage.firstLaunch"
    static let firstVersion = "usage.firstVersion"
    static let lastQuery = "usage.lastQuery"
    static let activeDays = "usage.activeDays"
    static let dailyCounts = "usage.dailyCounts"
    static let queryCountKey = "kQueryCountKey"
    static let queryCharacterCountKey = "kQueryCharacterCountKey"
    static let queryServiceRecordKey = "kQueryServiceRecordKey"
    static let totalUserCount = 1000
}

// MARK: - QueryServiceRecord

public class QueryServiceRecord {
    // MARK: Lifecycle

    public init() {}

    init(serviceType: ServiceType = .apple, queryCount: Int = 0, queryCharacterCount: Int = 0) {
        self.serviceType = serviceType
        self.queryCount = queryCount
        self.queryCharacterCount = queryCharacterCount
    }

    // MARK: Internal

    var serviceType: ServiceType = .apple
    var queryCount = 0
    var queryCharacterCount = 0
}
