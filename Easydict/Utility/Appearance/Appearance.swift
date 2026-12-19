//
//  Appearance.swift
//  Easydict
//
//  Created by yqing on 2023/12/25.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Defaults

// MARK: - AppearanceType

enum AppearanceType: Int, CaseIterable, Defaults.Serializable, CustomStringConvertible {
    case followSystem = 0
    case light
    case dark

    // MARK: Internal

    var title: String {
        switch self {
        case .followSystem:
            NSLocalizedString("appearanceType_followSystem", comment: "")
        case .light:
            NSLocalizedString("appearanceType_light", comment: "")
        case .dark:
            NSLocalizedString("appearanceType_dark", comment: "")
        }
    }

    var appKitAppearance: NSAppearance? {
        switch self {
        case .followSystem:
            nil
        case .light:
            NSAppearance(named: .aqua)
        case .dark:
            NSAppearance(named: .darkAqua)
        }
    }

    // MARK: CustomStringConvertible

    var description: String {
        title
    }
}
