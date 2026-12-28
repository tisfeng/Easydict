//
//  AppTriggerStore.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

enum AppTriggerStore {
    // MARK: Internal

    /// Disabled app trigger configurations for select-text.
    static var rules: [AppTriggerConfig] {
        get {
            let storedArray = UserDefaults.standard.array(forKey: key) as? [NSDictionary]
            let appModels = AppTriggerConfig.appModels(from: storedArray ?? [])

            if storedArray == nil {
                let keychainApp = AppTriggerConfig(appBundleID: "com.apple.keychainaccess", triggerType: [])
                return [keychainApp]
            }

            return appModels
        }
        set {
            let dictArray = AppTriggerConfig.dictionaryArray(from: newValue)
            UserDefaults.standard.set(dictArray, forKey: key)
        }
    }

    // MARK: Private

    private static let key = "kAppModelTriggerListKey"
}
