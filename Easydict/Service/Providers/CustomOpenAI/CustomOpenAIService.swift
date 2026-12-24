//
//  CustomOpenAIService.swift
//  Easydict
//
//  Created by phlpsong on 2024/2/16.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - CustomOpenAIService

class CustomOpenAIService: BaseOpenAIService {
    // MARK: Public

    public override func supportsOCR() -> Bool { true }

    public override func name() -> String {
        Self.displayName(for: uuid)
    }

    public override func serviceType() -> ServiceType {
        .customOpenAI
    }

    // MARK: Internal

    override var supportsStreamingToggle: Bool { true }

    override func serviceTypeWithUniqueIdentifier() -> String {
        guard !uuid.isEmpty else {
            return ServiceType.customOpenAI.rawValue
        }
        return "\(ServiceType.customOpenAI.rawValue)#\(uuid)"
    }

    override func isDuplicatable() -> Bool {
        true
    }

    override func isDeletable(_ type: QueryWindowType) -> Bool {
        !uuid.isEmpty
    }

    override func configurationListItems() -> Any {
        StreamConfigurationView(
            service: self,
            showCustomNameSection: true,
            showStreamingToggle: true
        )
    }

    static func displayName(for uuid: String) -> String {
        let manual = customName(for: uuid)
        return manual.isEmpty ? defaultName(for: uuid) : manual
    }

    static func defaultName(for uuid: String) -> String {
        numberedName(Defaults[.customOpenAINameNumbers][uuid] ?? 1)
    }

    /// Keep one number per instance across all windows. Only the numeric suffix is persisted.
    static func updateNameNumbers(for serviceIDs: [String]) {
        var seen = Set<String>()
        var unnamed: [(id: String, uuid: String)] = []
        var reserved = Set<String>()
        for id in serviceIDs {
            let identifier = ServiceIdentifier(id)
            guard identifier.serviceType == .customOpenAI, seen.insert(identifier.uuid).inserted else { continue }
            let name = customName(for: identifier.uuid)
            if !name.isEmpty {
                reserved.insert(name)
            } else if identifier.uuid.isEmpty {
                // Prefer the original instance when numbering legacy configurations.
                unnamed.insert((id, identifier.uuid), at: 0)
            } else {
                unnamed.append((id, identifier.uuid))
            }
        }

        let saved = Defaults[.customOpenAINameNumbers]
        // Keep saved numbers for temporarily named instances and move only conflicting defaults.
        var numbers = saved.filter { seen.contains($0.key) }
        var occupied = Set(numbers.values)
        var next = (occupied.max() ?? 0) + 1
        for (_, uuid) in unnamed {
            let previous = numbers[uuid]
            var candidate = previous ?? next
            if previous != nil, !reserved.contains(numberedName(candidate)) { continue }
            while occupied.contains(candidate) || reserved.contains(numberedName(candidate)) {
                candidate += 1
            }
            numbers[uuid] = candidate
            occupied.insert(candidate)
            next = max(next, candidate + 1)
        }
        guard saved != numbers else { return }
        Defaults[.customOpenAINameNumbers] = numbers
        // A manual rename normally refreshes only the edited row.
        for (id, uuid) in unnamed where saved[uuid] != nil && saved[uuid] != numbers[uuid] {
            NotificationCenter.default.postServiceUpdateNotification(serviceType: id, autoQuery: false)
        }
    }

    // MARK: Private

    private static func customName(for uuid: String) -> String {
        Defaults[serviceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: "")]
    }

    private static func numberedName(_ number: Int) -> String {
        let base = I18nHelper.localizedString("service.custom_openai.name")
        return number > 1 ? "\(base) \(number)" : base
    }
}
