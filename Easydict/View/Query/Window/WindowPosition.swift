//
//  WindowPosition.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

public enum WindowPosition: UInt, CaseIterable, Defaults.Serializable, CustomLocalizedStringResourceConvertible,
    Sendable {
    case right = 0
    case mouse = 1
    case former = 2
    case center = 3

    // MARK: Public

    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .right:
            "setting.advance.window.fixed_window_position.right"
        case .mouse:
            "setting.advance.window.fixed_window_position.mouse"
        case .former:
            "setting.advance.window.fixed_window_position.former"
        case .center:
            "setting.advance.window.fixed_window_position.center"
        }
    }
}
