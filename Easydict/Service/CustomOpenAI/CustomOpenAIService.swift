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
        var unnamed: [String] = []
        var reserved = Set<String>()
        for id in serviceIDs {
            let identifier = ServiceIdentifier(id)
            guard identifier.serviceType == .customOpenAI, seen.insert(identifier.uuid).inserted else { continue }
            let name = customName(for: identifier.uuid)
            if !name.isEmpty {
                reserved.insert(name)
            } else if identifier.uuid.isEmpty {
                // Prefer the original instance when numbering legacy configurations.
                unnamed.insert("", at: 0)
            } else {
                unnamed.append(identifier.uuid)
            }
        }

        let saved = Defaults[.customOpenAINameNumbers]
        // A locale change or a temporary manual name must not renumber an existing instance.
        var numbers = saved.filter { seen.contains($0.key) }
        var next = (numbers.values.max() ?? 0) + 1
        for uuid in unnamed where numbers[uuid] == nil {
            while reserved.contains(numberedName(next)) { next += 1 }
            numbers[uuid] = next
            next += 1
        }
        if saved != numbers { Defaults[.customOpenAINameNumbers] = numbers }
    }

    // MARK: Private

    private static func customName(for uuid: String) -> String {
        Defaults[serviceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: "")]
    }

    private static func numberedName(_ number: Int) -> String {
        let base = I18nHelper.localizedString("custom_openai")
        return number > 1 ? "\(base) \(number)" : base
    }
}
