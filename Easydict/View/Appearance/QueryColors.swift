//
//  QueryColors.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - QueryColors

/// AppKit controls and dictionary CSS use the same text and background colors.
struct QueryColors {
    // MARK: Lifecycle

    private init(isDark: Bool) {
        self.isDark = isDark
        let textHex = isDark ? "#E0E0E0" : "#262626"
        let resultHex = isDark ? "#303132" : "#F6F6F6"
        self.textHex = textHex
        self.resultHex = resultHex
        self.text = .color(withHexString: textHex)
        self.result = .color(withHexString: resultHex)
        self.window = .color(withHexString: isDark ? "#232325" : "#FFFFFF")
        self.input = .color(withHexString: isDark ? resultHex : "#F4F4F4")
        self.header = .color(withHexString: isDark ? "#2C2D2E" : "#F1F1F1")
        self.tint = isDark ? .white : .black
    }

    // MARK: Internal

    static let light = QueryColors(isDark: false)
    static let dark = QueryColors(isDark: true)
    static let link = NSColor.color(withHexString: "#007AFF")

    let isDark: Bool
    let window: NSColor
    let input: NSColor
    let header: NSColor
    let tint: NSColor
    let text: NSColor
    let result: NSColor
    let textHex: String
    let resultHex: String

    static func palette(for appearance: NSAppearance) -> QueryColors {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

extension NSView {
    var queryColors: QueryColors {
        QueryColors.palette(for: window == nil ? NSApp.effectiveAppearance : effectiveAppearance)
    }
}
