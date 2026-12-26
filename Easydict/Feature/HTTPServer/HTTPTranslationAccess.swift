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

        guard let value = defaults.persistentDomain(forName: domain)?[Self.key] else {
            save()
            return
        }
        guard let data = value as? Data, let record = try? JSONDecoder().decode(Record.self, from: data) else {
            self.needsReset = true
            return
        }
        // Version 1 stored grants without a user-managed list.
        if record.version == 1 {
            save()
            return
        }
        guard record.version == 2, let members = record.addedServiceIDs else {
            self.needsReset = true
            return
        }

        let grants = Set(record.allowedServiceIDs)
        if record.needsReview == true {
            // Only disabled entries could have been added manually since the automatic import.
            self.addedServiceIDs = validAdditions(members.filter { !grants.contains($0) })
        } else {
            self.addedServiceIDs = validAdditions(members)
            self.allowedServiceIDs = grants.intersection(addedServiceIDs)
            if members == addedServiceIDs, grants == allowedServiceIDs { return }
        }
        save()
    }

    // MARK: Internal

    static var shared: HTTPTranslationAccess { ServiceStore.shared.httpTranslationAccess }

    @Published private(set) var serviceIDs: [String]
    @Published private(set) var addedServiceIDs: [String] = []
    @Published private(set) var allowedServiceIDs = Set<String>()
    @Published private(set) var needsReset = false

    /// A saved grant can keep a CLI running only while the local server is listening.
    func activeCLIServiceTypes(listening: some Publisher<Bool, Never>) -> some Publisher<Set<ServiceType>, Never> {
        $allowedServiceIDs.combineLatest(listening)
            .map { ids, listening -> Set<ServiceType> in
                guard listening else { return [] }
                return Set(ids.compactMap { id in
                    let metadata = QueryServiceFactory.shared.metadata(withTypeId: id)
                    return metadata?.apiKeyRequirement == .agentCLI ? metadata?.serviceType : nil
                })
            }
            .removeDuplicates()
    }

    func refresh(savedIDs: [String]) {
        let catalog = Self.catalog(savedIDs)
        guard serviceIDs != catalog else { return }
        serviceIDs = catalog
        let remaining = addedServiceIDs.filter { catalog.contains($0) }
        guard remaining != addedServiceIDs else { return }
        addedServiceIDs = remaining
        allowedServiceIDs.formIntersection(remaining)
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
        save()
    }

    func setAllowed(_ allowed: Bool, for id: String) {
        guard !needsReset, addedServiceIDs.contains(id) else { return }
        if allowed {
            allowedServiceIDs.insert(id)
        } else {
            allowedServiceIDs.remove(id)
        }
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
        var needsReview: Bool?
    }

    private static let key = "httpTranslationAccess"

    private let defaults: UserDefaults

    private static func catalog(_ savedIDs: [String]) -> [String] {
        let factory = QueryServiceFactory.shared
        var seen = Set<String>()
        // MDict returns a WebView page that the HTTP response cannot represent.
        let registered = factory.allServiceTypeIDs.filter {
            $0 != ServiceType.mDict.rawValue && seen.insert($0).inserted
        }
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
            allowedServiceIDs: allowedServiceIDs.sorted()
        )
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
