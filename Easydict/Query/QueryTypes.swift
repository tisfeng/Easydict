//
//  QueryTypes.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

// MARK: - ActionType

/// Identifies the input path independently of the visible query window.
public enum ActionType: String, Sendable {
    case none
    case autoSelectQuery = "auto_select_query"
    case shortcutQuery = "shortcut_query"
    case inputQuery = "input_query"
    case ocrQuery = "ocr_query"
    case screenshotOCR = "silent_screenshot_ocr"
    case invokeQuery = "invoke_query"
    case pasteboardOCR = "pasteboard_ocr"
    case pasteboardTranslate = "pasteboard_translate"
    case translateAndReplace = "translate_and_replace"
    case polishAndReplace = "polish_and_replace"
}

// MARK: - QueryTextType

/// The flags can be combined in service preferences and are sent as a number over HTTP.
public struct QueryTextType: OptionSet, Hashable, Sendable {
    // MARK: Lifecycle

    public init(rawValue: UInt) { self.rawValue = rawValue }

    // MARK: Public

    public static let translation = Self(rawValue: 1 << 0)
    public static let dictionary = Self(rawValue: 1 << 1)
    public static let sentence = Self(rawValue: 1 << 2)

    public let rawValue: UInt
}
