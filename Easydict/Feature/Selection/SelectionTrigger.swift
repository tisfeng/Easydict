//
//  SelectionTrigger.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

// MARK: - SelectionMethod

enum SelectionMethod: String, Sendable {
    case accessibility = "accessibility_select_text"
    case simulatedKey = "simulate_key_select_text"
    case appleScript = "applescript_select_text"
    case menuBarActionCopy = "menu_bar_action_copy_select_text"
}

// MARK: - SelectionTrigger

/// The same persisted flags apply to app-specific overrides and incoming pointer events.
struct SelectionTrigger: OptionSet, Hashable, Sendable {
    static let doubleClick = Self(rawValue: 1 << 0)
    static let tripleClick = Self(rawValue: 1 << 1)
    static let dragged = Self(rawValue: 1 << 2)
    static let shift = Self(rawValue: 1 << 3)
    static let selectAllShortcut = Self(rawValue: 1 << 4)

    let rawValue: UInt

    var analyticsName: String {
        switch self {
        case .doubleClick: "double_click"
        case .tripleClick: "triple_click"
        case .dragged: "dragged"
        case .shift: "shift"
        case .selectAllShortcut: "select_all_shortcut"
        default: "none"
        }
    }
}
