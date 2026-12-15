//
//  Notification+Name.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/7.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

/// Swift Notification.Name extensions
extension Notification.Name {
    static let serviceHasUpdated = Notification.Name("serviceHasUpdated")
    static let cliModelsDidChange = Notification.Name("cliModelsDidChange")
    static let openSettings = Notification.Name("EZOpenSettingsNotification")
    static let languagePreferenceChanged = Notification.Name(
        I18nHelper.languagePreferenceChangedNotification
    )
    static let linkButtonUpdated = Notification.Name("EZQuickLinkButtonUpdateNotification")
    static let didChangeFontSize = Notification.Name("didChangeFontSize")
    static let didChangeWindowConfiguration = Notification.Name("didChangeWindowConfiguration")

    static let maxWindowHeightSettingsChanged = Notification.Name("maxWindowHeightSettingsChanged")

    static let vocabularyNotebookWriteFailed = Notification.Name("vocabularyNotebookWriteFailed")
}

// MARK: - UserInfoKey

enum UserInfoKey {
    static let windowType = "windowType"
    static let serviceType = "serviceType"
    static let autoQuery = "autoQuery"

    static let vocabularyNotebookDirectory = "vocabularyNotebookDirectory"
}

extension NotificationCenter {
    func postServiceUpdateNotification(
        serviceType: String = "",
        windowType: QueryWindowType = .none,
        autoQuery: Bool = false
    ) {
        let userInfo: [String: Any] = [
            UserInfoKey.serviceType: serviceType,
            UserInfoKey.windowType: windowType.rawValue,
            UserInfoKey.autoQuery: autoQuery,
        ]
        let notification = Notification(name: .serviceHasUpdated, userInfo: userInfo)
        post(notification)
    }
}
