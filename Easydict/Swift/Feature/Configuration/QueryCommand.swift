//
//  QueryCommand.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults

// MARK: - QueryCommand

/// Commands entered into the query field. External application URLs only accept text queries.
enum QueryCommand: Equatable {
    case open(URL)
    case write([String: String])
    case read(String)
    case exportPreferences
    case resetPreferences
    case invalid

    // MARK: Lifecycle

    init?(_ input: String) {
        guard let components = URLComponents(string: input.trim()),
              components.scheme == "easydict" || components.scheme == "easydictd" else { return nil }
        switch components.host {
        case "query":
            guard let url = components.url else { self = .invalid; return }
            self = .open(url)
        case "writeKeyValue":
            var values = [String: String]()
            for item in components.queryItems ?? [] where Self.permits(item.name) {
                if let value = item.value { values[item.name] = value }
            }
            self = .write(values)
        case "readValueOfKey":
            self = .read(components.query ?? "")
        case "saveUserDefaultsDataToDownloadFolder":
            self = .exportPreferences
        case "resetUserDefaultsData":
            self = .resetPreferences
        default:
            self = .invalid
        }
    }

    // MARK: Internal

    var changesSettings: Bool {
        switch self {
        case .resetPreferences, .write: true
        default: false
        }
    }

    @MainActor
    func perform() -> (success: Bool, message: String?) {
        switch self {
        case let .open(url):
            return (NSWorkspace.shared.open(url), nil)
        case let .write(values):
            guard !values.isEmpty else { return (false, "Write Failed") }
            let wasBeta = MyConfiguration.shared.beta
            for (key, value) in values {
                UserDefaults.standard.set(value, forKey: key)
            }
            if !wasBeta, MyConfiguration.shared.beta {
                MyConfiguration.shared.enableBetaFeaturesIfNeeded()
            }
            return (true, "Write Success")
        case let .read(key):
            guard Self.permits(key), let value = UserDefaults.standard.string(forKey: key) else {
                return (false, nil)
            }
            value.copyToPasteboard()
            return (true, value)
        case .exportPreferences:
            MyConfiguration.shared.saveUserDefaultsDataToDownloadFolder()
            return (true, "Save Success")
        case .resetPreferences:
            MyConfiguration.shared.resetUserDefaultsData()
            LocalStorage.destroySharedInstance()
            MyConfiguration.destroySharedInstance()
            return (true, "Reset Success")
        case .invalid:
            return (false, "Invalid Easydict Action")
        }
    }

    // MARK: Private

    private static let keys: Set<String> = [
        Defaults.Keys.enableBetaFeature.name, Defaults.Keys.deepLAuth.name,
        Defaults.Keys.deepLTranslateEndPointKey.name,
        Defaults.Keys.niuTransAPIKey.name, Defaults.Keys.caiyunToken.name, Defaults.Keys.bingCookieKey.name,
        Defaults.Keys.aliAccessKeyId.name, Defaults.Keys.aliAccessKeySecret.name,
        Defaults.Keys.volcanoAccessKeyID.name, Defaults.Keys.volcanoSecretAccessKey.name,
        Defaults.Keys.doubaoAPIKey.name, "IntelligentQueryMode",
    ]

    private static func permits(_ key: String) -> Bool {
        let prefix = String(key.prefix { $0 != "-" })
        return keys.contains(prefix) || QueryServiceFactory.shared.allServiceTypeIDs.contains(prefix)
    }
}

// MARK: - QueryCommandHandler

/// Handles a command before any service can receive the text, including malformed actions.
@MainActor
final class QueryCommandHandler: NSObject {
    @objc(handle:screen:clearInput:)
    static func handle(_ text: String, screen: NSScreen?, clearInput: () -> ()) -> Bool {
        guard let command = QueryCommand(text) else { return false }
        let result = command.perform()
        let fallback = result.success
            ? NSLocalizedString("toast.url_scheme.success", comment: "")
            : NSLocalizedString("toast.url_scheme.failed", comment: "")
        let message = result.message.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        EZToastBridge.showMessage(message, kind: result.success ? .success : .error, screen: screen)
        if result.success {
            clearInput()
            if command.changesSettings { NotificationCenter.default.postServiceUpdateNotification() }
        }
        return true
    }
}
