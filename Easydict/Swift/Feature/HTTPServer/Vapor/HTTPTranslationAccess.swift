//
//  HTTPTranslationAccess.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Foundation

/// One authorization decision per request. Only window membership changes rebuild the catalog.
@MainActor
final class HTTPTranslationAccess: ObservableObject {
    // MARK: Lifecycle

    init(defaults: UserDefaults, domain: String, savedIDs: [String]) {
        self.defaults = defaults
        self.serviceIDs = Self.catalog(savedIDs)

        // Ignore registered defaults and launch arguments when deciding whether this is an upgrade.
        let persisted = defaults.persistentDomain(forName: domain) ?? [:]
        if let value = persisted[Self.key] {
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.version == 1 else {
                self.needsReset = true
                return
            }
            self.needsReview = record.needsReview ?? false
            self.allowedServiceIDs = Set(record.allowedServiceIDs).intersection(serviceIDs)
            if allowedServiceIDs.count == record.allowedServiceIDs.count { return }
        } else if persisted["enableHTTPServer"] as? Bool == true {
            self.allowedServiceIDs = Set(serviceIDs)
            self.needsReview = true
        }
        save()
    }

    // MARK: Internal

    static var shared: HTTPTranslationAccess { LocalStorage.shared().httpTranslationAccess }

    @Published private(set) var serviceIDs: [String]
    @Published private(set) var allowedServiceIDs = Set<String>()
    @Published private(set) var needsReview = false
    @Published private(set) var needsReset = false

    func refresh(savedIDs: [String]) {
        let catalog = Self.catalog(savedIDs)
        guard serviceIDs != catalog else { return }
        serviceIDs = catalog
        let remaining = allowedServiceIDs.intersection(catalog)
        guard remaining != allowedServiceIDs else { return }
        allowedServiceIDs = remaining
        save()
    }

    func setAllowed(_ allowed: Bool, for id: String) {
        guard !needsReset, serviceIDs.contains(id) else { return }
        if allowed {
            allowedServiceIDs.insert(id)
        } else {
            allowedServiceIDs.remove(id)
        }
        needsReview = false
        save()
    }

    /// Replace an unreadable record only after an explicit user action.
    func resetInvalidRecord() {
        guard needsReset else { return }
        needsReset = false
        save()
    }

    // MARK: Private

    private struct Record: Codable {
        let version: Int
        let allowedServiceIDs: [String]
        let needsReview: Bool?
    }

    private static let key = "httpTranslationAccess"

    private let defaults: UserDefaults

    private static func catalog(_ savedIDs: [String]) -> [String] {
        let factory = QueryServiceFactory.shared
        var seen = Set<String>()
        let registered = factory.allServiceTypeIDs.filter { seen.insert($0).inserted }
        let instances = savedIDs.filter { id in
            guard let metadata = factory.metadata(withTypeId: id),
                  metadata.allowsMultipleInstances, !metadata.uuid.isEmpty,
                  !metadata.uuid.contains("#") else { return false }
            return seen.insert(id).inserted
        }
        return registered + instances
    }

    private func save() {
        let record = Record(version: 1, allowedServiceIDs: allowedServiceIDs.sorted(), needsReview: needsReview)
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
