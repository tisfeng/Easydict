//
//  AppConfiguration+Query.swift
//  Easydict
//
//  Created by tisfeng on 2024/10/24.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: Window Frame

extension AppConfiguration {
    func windowFrameWithType(_ windowType: QueryWindowType) -> CGRect {
        Defaults[.windowFrame(for: windowType)]
    }

    func setWindowFrame(_ frame: CGRect, windowType: QueryWindowType) {
        Defaults[.windowFrame(for: windowType)] = frame
    }
}

// MARK: Intelligent Query Text Type of Service

extension AppConfiguration {
    func setIntelligentQueryTextType(_ queryTextType: QueryTextType, serviceType: ServiceType) {
        Defaults[.intelligentQueryTextType(for: serviceType)] = queryTextType
    }

    func intelligentQueryTextTypeForServiceType(_ serviceType: ServiceType) -> QueryTextType {
        Defaults[.intelligentQueryTextType(for: serviceType)]
    }
}

// MARK: Intelligent Query Text Type of Service

extension AppConfiguration {
    func setQueryTextType(_ queryTextType: QueryTextType, serviceType: ServiceType) {
        Defaults[.queryTextType(for: serviceType)] = queryTextType
    }

    func queryTextTypeForServiceType(_ serviceType: ServiceType) -> QueryTextType {
        Defaults[.queryTextType(for: serviceType)]
    }
}

// MARK: Intelligent Query Mode

extension AppConfiguration {
    func setIntelligentQueryMode(_ enabled: Bool, windowType: QueryWindowType) {
        let key = "IntelligentQueryMode-window\(windowType.rawValue)"
        let stringValue = "\(enabled)"
        UserDefaults.standard.set(stringValue, forKey: key)

        let parameters =
            [
                "enabled": enabled,
                "window_type": windowType.rawValue,
            ] as [String: Any]

        AnalyticsService.logEvent(withName: "intelligent_query_mode", parameters: parameters)
    }

    func intelligentQueryModeForWindowType(_ windowType: QueryWindowType) -> Bool {
        let key = "IntelligentQueryMode-window\(windowType.rawValue)"
        return UserDefaults.standard.bool(forKey: key)
    }
}

// MARK: Window Configuration

extension AppConfiguration {
    func showInputTextField(key: WindowConfigurationKey, windowType: QueryWindowType) -> Bool {
        Defaults[windowConfigurationKey(key, windowType: windowType, defaultValue: true)]
    }
}

// MARK: Input Field Collapsed State

extension AppConfiguration {
    func inputFieldCollapsed(windowType: QueryWindowType) -> Bool {
        Defaults[.inputFieldCollapsed(for: windowType)]
    }

    func setInputFieldCollapsed(_ collapsed: Bool, windowType: QueryWindowType) {
        Defaults[.inputFieldCollapsed(for: windowType)] = collapsed
    }
}
