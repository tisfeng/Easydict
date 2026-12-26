//
//  SelectionCopy.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import ApplicationServices
import Foundation
import SelectedTextKit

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

    /// Returns `true` only when the frontmost app exposes no Copy menu item.
    /// A disabled Copy menu item indicates there is no copyable selection, so falling back
    /// to simulated `Cmd+C` (+ AppleScript alert-volume muting) would only create a stale
    /// pasteboard window.
    static func shouldFallbackToSimulatedKey(afterMenuActionError error: Error) -> Bool {
        (error as? AXError) == .noMenuItem
    }

    func read(preference: ForceGetSelectedTextType) async -> SelectedTextSnapshot? {
        guard isCurrent(), !Task.isCancelled else { return nil }
        logInfo("Selection copy preference: \(preference)")
        if preference == .menuBarActionCopy {
            guard allows(.menuBarActionCopy) else {
                return nil
            }
            switch await menuCopy(trim: true) {
            case let .selected(selection):
                return selection
            case .empty:
                return nil
            case let .failed(error):
                guard isCurrent(),
                      !Task.isCancelled,
                      Self.shouldFallbackToSimulatedKey(afterMenuActionError: error),
                      allows(.simulatedShortcutCopy)
                else {
                    return nil
                }
                logInfo("No copy menu item, trying shortcut")
                return await shortcutCopy()
            }
        } else {
            let canCopy = allows(.simulatedShortcutCopy)
            let selection = canCopy ? await shortcutCopy() : nil
            if let text = selection?.text, !text.isEmpty {
                return selection
            }
            guard isCurrent(), !Task.isCancelled else { return nil }
            logInfo("Shortcut unavailable or empty, trying menu copy")
            if case let .selected(menuSelection) = await menuCopy(trim: false) {
                return menuSelection
            }
            return nil
        }
    }

    // MARK: Private

    private enum MenuCopyOutcome {
        case selected(SelectedTextSnapshot)
        case empty
        case failed(Error)
    }

    private let context: AppContextProvider
    private let utility: SystemUtility
    private let isCurrent: () -> Bool

    private func allows(_ method: ForceGetSelectedTextType) -> Bool {
        context.frontmostAppTriggerType(forceGetSelectedTextType: method).contains(EventMonitor.shared.triggerType)
    }

    private func shortcutCopy() async -> SelectedTextSnapshot? {
        guard isCurrent(), !Task.isCancelled else { return nil }
        do {
            let text = try await utility.getSelectedText(strategy: .shortcut)
            guard isCurrent(), !Task.isCancelled else { return nil }
            return snapshot(text, method: .simulatedKey)
        } catch {
            logError("Shortcut copy failed: \((error as NSError).code)")
            return nil
        }
    }

    private func menuCopy(trim: Bool) async -> MenuCopyOutcome {
        guard isCurrent(), !Task.isCancelled else { return .empty }
        do {
            let text = try await utility.getSelectedText(strategy: .menuAction) ?? ""
            guard isCurrent(), !Task.isCancelled else { return .empty }
            let value = trim ? text.trim() : text
            guard !value.isEmpty else {
                logInfo("Menu copy returned no text")
                return .empty
            }
            return .selected(snapshot(value, method: .menuBarActionCopy))
        } catch {
            logError("Menu copy failed: \((error as NSError).code)")
            return .failed(error)
        }
    }

    private func snapshot(_ text: String?, method: SelectionMethod) -> SelectedTextSnapshot {
        let editable = utility.isFocusedTextField()
        isEditable = editable
        return .init(text: text, selectTextType: method, isEditable: editable)
    }
}
