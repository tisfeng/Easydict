//
//  QueryWindowType.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

/// Raw values are part of the on-disk keys for window settings and service lists.
public enum QueryWindowType: Int, Defaults.Serializable, CustomLocalizedStringResourceConvertible, Sendable {
    case none = -1
    case main = 0
    case mini = 1
    case fixed = 2
    case screenshotOverlay = 3

    // MARK: Public

    public static let availableOptions: [Self] = [.mini, .fixed]

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .fixed:
            "query.window.fixed"
        case .main:
            "query.window.main"
        case .mini:
            "query.window.mini"
        case .screenshotOverlay:
            "setting.service.screenshot_overlay"
        case .none:
            "query.window.none"
        }
    }

    // MARK: Internal

    var analyticsName: String {
        switch self {
        case .main: "main_window"
        case .mini: "mini_window"
        case .fixed: "fixed_window"
        case .screenshotOverlay: "screenshot_overlay"
        case .none: "none_window"
        }
    }
}
