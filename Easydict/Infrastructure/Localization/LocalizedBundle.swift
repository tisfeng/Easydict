//
//  LocalizedBundle.swift
//  Easydict
//
//  Created by choykarl on 2024/3/23.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

final class LocalizedBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        let bundle = I18nHelper.shared.localizedBundle
        guard bundle !== self else { return super.localizedString(forKey: key, value: value, table: tableName) }
        return bundle.localizedString(forKey: key, value: value, table: tableName)
    }

    /// Install before any localized string is read, including startup diagnostics.
    static func install() {
        object_setClass(Bundle.main, LocalizedBundle.self)
    }
}
