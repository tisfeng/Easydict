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

enum AppearanceType: Int, CaseIterable, Defaults.Serializable, CustomStringConvertible,
    CustomLocalizedStringResourceConvertible {
    case followSystem = 0
    case light
    case dark

    // MARK: Internal

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .followSystem:
            "setting.general.appearance.follow_system"
        case .light:
            "setting.general.appearance.light"
        case .dark:
            "setting.general.appearance.dark"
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
        I18nHelper.localizedString(localizedStringResource)
    }
}
