//
//  SelectionCopy.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Applies the configured copy order for a single forced selection request.
final class SelectionCopy {
    // MARK: Lifecycle

    init(context: AppContextProvider, utility: SystemUtility) {
        self.context = context
        self.utility = utility
    }

    // MARK: Internal

    private(set) var isEditable: Bool?

    func read(preference: ForceGetSelectedTextType, completion: @escaping (SelectedTextSnapshot?) -> ()) {
        if preference == .menuBarActionCopy {
            guard allows(.menuBarActionCopy) else {
                completion(nil)
                return
            }
            Task {
                if let selection = await menuCopy(trim: true) {
                    completion(selection)
                } else if !utility.hasEnabledCopyMenuItem(), allows(.simulatedShortcutCopy) {
                    completion(await shortcutCopy())
                } else {
                    completion(nil)
                }
            }
        } else {
            let canCopy = allows(.simulatedShortcutCopy)
            Task {
                let selection = canCopy ? await shortcutCopy() : nil
                if let text = selection?.text, !text.isEmpty {
                    completion(selection)
                } else {
                    completion(await menuCopy(trim: false))
                }
            }
        }
    }

    // MARK: Private

    private let context: AppContextProvider
    private let utility: SystemUtility

    private func allows(_ method: ForceGetSelectedTextType) -> Bool {
        context.frontmostAppTriggerType(forceGetSelectedTextType: method).contains(EventMonitor.shared.triggerType)
    }

    private func shortcutCopy() async -> SelectedTextSnapshot? {
        do {
            let text = try await utility.getSelectedText(strategy: .shortcut)
            return snapshot(text, method: .simulatedKey)
        } catch {
            return nil
        }
    }

    private func menuCopy(trim: Bool) async -> SelectedTextSnapshot? {
        guard let text = try? await utility.getSelectedText(strategy: .menuAction) else { return nil }
        let value = trim ? text.trim() : text
        return value.isEmpty ? nil : snapshot(value, method: .menuBarActionCopy)
    }

    private func snapshot(_ text: String?, method: SelectionMethod) -> SelectedTextSnapshot {
        let editable = utility.isFocusedTextField()
        isEditable = editable
        return .init(text: text, selectTextType: method, isEditable: editable)
    }
}
