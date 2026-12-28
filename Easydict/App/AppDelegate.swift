//
//  AppDelegate.swift
//  Easydict
//
//  Created by tisfeng on 2022/10/30.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Combine
import Defaults

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: Internal

    func applicationDidFinishLaunching(_ notification: Notification) {
        logInfo("程序启动")
        // Shortcut setup consumes the first-launch flag.
        QueryUsageStore.shared.recordLaunch(
            isFirstLaunch: Defaults[.firstLaunch],
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        )
        ShortcutManager.shared.setupShortcut()
        QueryWindowManager.shared.showMainWindowIfNeeded()
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        // Activating the app can change the key window before the title bar posts openSettings.
        NotificationCenter.default.publisher(for: NSMenu.willSendActionNotification)
            .sink { [weak self] notification in
                let item = notification.userInfo?["MenuItem"] as? NSMenuItem
                self?.menuTitleBar = item?.target as? QueryTitleBar
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .openSettings)
            .sink { [weak self] _ in
                let source = self?.menuTitleBar?.window as? QueryWindow
                ServiceSettingsContext.shared.miniRequestID = source?.windowType == .mini ? UUID() : nil
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .sink { notification in
                guard let window = notification.object as? NSWindow,
                      window.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" else { return }
                ServiceSettingsContext.shared.miniRequestID = nil
            }
            .store(in: &subscriptions)
        NSApp.appearance = AppConfiguration.shared.appearance.appKitAppearance
        NotificationCenter.default.publisher(for: .vocabularyNotebookWriteFailed)
            .receive(on: DispatchQueue.main)
            .sink { notification in
                let directory = notification.userInfo?[UserInfoKey.vocabularyNotebookDirectory] as? String
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = I18nHelper.localizedString("vocabulary_notebook.write_failed_message")
                alert.informativeText = directory ?? ""
                alert.addButton(withTitle: I18nHelper.localizedString("common.ok"))
                alert.runModal()
            }
            .store(in: &subscriptions)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        QueryWindowManager.shared.showMainWindowIfNeeded()
        return true
    }

    // MARK: Private

    private weak var menuTitleBar: QueryTitleBar?
    private var subscriptions = Set<AnyCancellable>()

    @objc
    private func handleURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let query = QueryURL.parse(rawURL) else { return }
        QueryWindowManager.shared.showFloating(
            query.windowType ?? AppConfiguration.shared.shortcutSelectTranslateWindowType,
            queryText: query.text, autoQuery: true,
            actionType: .invokeQuery
        )
    }
}

// MARK: - QueryURL

/// Only explicit text queries may enter through Apple events.
enum QueryURL {
    // MARK: Internal

    static func isAppURL(_ text: String) -> Bool {
        guard let separator = text.range(of: "://") else { return false }
        return isAppScheme(String(text[..<separator.lowerBound]).removeInvisibleChar().trim())
    }

    static func parse(_ rawURL: String) -> (text: String, windowType: QueryWindowType?)? {
        guard let separator = rawURL.range(of: "://query?"),
              isAppScheme(String(rawURL[..<separator.lowerBound])) else { return nil }

        var parameters = rawURL[separator.upperBound...]
        let windowType: QueryWindowType?
        // Read the optional window before text so legacy links can still carry raw ampersands.
        if parameters.hasPrefix("windowType=") {
            let parts = parameters.dropFirst("windowType=".count)
                .split(separator: "&", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            switch parts[0] {
            case "mini": windowType = .mini
            case "fixed": windowType = .fixed
            default: return nil
            }
            parameters = parts[1]
        } else {
            windowType = nil
        }
        guard parameters.hasPrefix("text=") else { return nil }

        // PopClip can supply unescaped ampersands, hashes, slashes and literal percent signs.
        // Decode once, keeping encoded plus signs distinct from spaces.
        let encoded = parameters.dropFirst("text=".count).replacingOccurrences(of: "+", with: " ")
        let query = (encoded.removingPercentEncoding ?? encoded).removeInvisibleChar().trim()
        guard !query.isEmpty, !isAppURL(query) else { return nil }
        return (query, windowType)
    }

    // MARK: Private

    private static func isAppScheme(_ scheme: String) -> Bool {
        ["easydict", "easydictd"].contains(scheme.lowercased())
    }
}
