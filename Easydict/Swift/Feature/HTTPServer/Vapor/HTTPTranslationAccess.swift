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
                  record.version == 1 || (record.version == 2 && record.addedServiceIDs != nil) else {
                self.needsReset = true
                return
            }
            // Version 1 stored only grants. Preserve them in catalog order, including an empty selection.
            let grants = Set(record.allowedServiceIDs)
            if record.version == 1 {
                self.addedServiceIDs = serviceIDs.filter { grants.contains($0) }
            } else if let members = record.addedServiceIDs {
                self.addedServiceIDs = validAdditions(members)
            }
            self.allowedServiceIDs = grants.intersection(addedServiceIDs)
            self.needsReview = record.needsReview == true && !allowedServiceIDs.isEmpty
            if record.version == 2, record.addedServiceIDs == addedServiceIDs, grants == allowedServiceIDs { return }
        } else if persisted["enableHTTPServer"] as? Bool == true {
            self.addedServiceIDs = serviceIDs
            self.allowedServiceIDs = Set(serviceIDs)
            self.needsReview = true
        }
        save()
    }

    // MARK: Internal

    static var shared: HTTPTranslationAccess { LocalStorage.shared().httpTranslationAccess }

    @Published private(set) var serviceIDs: [String]
    @Published private(set) var addedServiceIDs: [String] = []
    @Published private(set) var allowedServiceIDs = Set<String>()
    @Published private(set) var needsReview = false
    @Published private(set) var needsReset = false

    func refresh(savedIDs: [String]) {
        let catalog = Self.catalog(savedIDs)
        guard serviceIDs != catalog else { return }
        serviceIDs = catalog
        let remaining = addedServiceIDs.filter { catalog.contains($0) }
        guard remaining != addedServiceIDs else { return }
        addedServiceIDs = remaining
        allowedServiceIDs.formIntersection(remaining)
        if allowedServiceIDs.isEmpty { needsReview = false }
        save()
    }

    func addServices(_ ids: [String]) {
        guard !needsReset else { return }
        let additions = validAdditions(ids)
        guard !additions.isEmpty else { return }
        addedServiceIDs.append(contentsOf: additions)
        save()
    }

    func removeService(_ id: String) {
        guard !needsReset, addedServiceIDs.contains(id) else { return }
        allowedServiceIDs.remove(id)
        addedServiceIDs.removeAll { $0 == id }
        needsReview = false
        save()
    }

    func setAllowed(_ allowed: Bool, for id: String) {
        guard !needsReset, addedServiceIDs.contains(id) else { return }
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
        let addedServiceIDs: [String]?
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

    private func validAdditions(_ ids: [String]) -> [String] {
        var available = Set(serviceIDs).subtracting(addedServiceIDs)
        return ids.filter { available.remove($0) != nil }
    }

    private func save() {
        let record = Record(
            version: 2, addedServiceIDs: addedServiceIDs,
            allowedServiceIDs: allowedServiceIDs.sorted(), needsReview: needsReview
        )
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
