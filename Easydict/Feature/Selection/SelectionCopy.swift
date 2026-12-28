//
//  SelectionCopy.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Applies the configured copy order for a single forced selection request.
final class SelectionCopy {
    // MARK: Lifecycle

    init(context: AppContextProvider, utility: SystemUtility, isCurrent: @escaping () -> Bool) {
        self.context = context
        self.utility = utility
        self.isCurrent = isCurrent
    }

    // MARK: Internal

    private(set) var isEditable: Bool?

    func read(preference: ForceGetSelectedTextType, completion: @escaping (SelectedTextSnapshot?) -> ()) {
        logInfo("Selection copy preference: \(preference)")
        if preference == .menuBarActionCopy {
            guard allows(.menuBarActionCopy) else {
                completion(nil)
                return
            }
            Task {
                if let selection = await menuCopy(trim: true) {
                    completion(selection)
                } else if isCurrent(), !utility.hasEnabledCopyMenuItem(), allows(.simulatedShortcutCopy) {
                    logInfo("No enabled copy menu item, trying shortcut")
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
                } else if isCurrent() {
                    logInfo("Shortcut unavailable or empty, trying menu copy")
                    completion(await menuCopy(trim: false))
                } else {
                    completion(nil)
                }
            }
        }
    }

    // MARK: Private

    private let context: AppContextProvider
    private let utility: SystemUtility
    private let isCurrent: () -> Bool

    private func allows(_ method: ForceGetSelectedTextType) -> Bool {
        context.frontmostAppTriggerType(forceGetSelectedTextType: method).contains(EventMonitor.shared.triggerType)
    }

    private func shortcutCopy() async -> SelectedTextSnapshot? {
        guard isCurrent() else { return nil }
        do {
            let text = try await utility.getSelectedText(strategy: .shortcut)
            guard isCurrent() else { return nil }
            return snapshot(text, method: .simulatedKey)
        } catch {
            logError("Shortcut copy failed: \((error as NSError).code)")
            return nil
        }
    }

    private func menuCopy(trim: Bool) async -> SelectedTextSnapshot? {
        guard isCurrent() else { return nil }
        do {
            let text = try await utility.getSelectedText(strategy: .menuAction) ?? ""
            guard isCurrent() else { return nil }
            let value = trim ? text.trim() : text
            guard !value.isEmpty else {
                logInfo("Menu copy returned no text")
                return nil
            }
            return snapshot(value, method: .menuBarActionCopy)
        } catch {
            logError("Menu copy failed: \((error as NSError).code)")
            return nil
        }
    }

    private func snapshot(_ text: String?, method: SelectionMethod) -> SelectedTextSnapshot {
        let editable = utility.isFocusedTextField()
        isEditable = editable
        return .init(text: text, selectTextType: method, isEditable: editable)
    }
}
