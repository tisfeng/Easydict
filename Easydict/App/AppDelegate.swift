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

    private var subscriptions = Set<AnyCancellable>()

    @objc
    private func handleURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let query = QueryURL.text(from: rawURL) else { return }
        QueryWindowManager.shared.showFloating(
            AppConfiguration.shared.shortcutSelectTranslateWindowType, queryText: query, autoQuery: true,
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

    static func isAppURLInput(_ text: String) -> Bool {
        isAppURL(text) || isAppURL(text.handlingInputText())
    }

    static func isOCRAppURL(_ text: String) -> Bool {
        matchesOCRAppURL(text) || matchesOCRAppURL(text.handlingInputText())
    }

    static func text(from rawURL: String) -> String? {
        guard let separator = rawURL.range(of: "://query?text="),
              isAppScheme(String(rawURL[..<separator.lowerBound])) else { return nil }

        // PopClip can supply unescaped ampersands, hashes, slashes and literal percent signs.
        // Decode once, keeping encoded plus signs distinct from spaces.
        let encoded = rawURL[separator.upperBound...].replacingOccurrences(of: "+", with: " ")
        let query = (encoded.removingPercentEncoding ?? encoded).removeInvisibleChar().trim()
        guard !query.isEmpty, !isAppURL(query) else { return nil }
        return query
    }

    // MARK: Private

    private static func isAppScheme(_ scheme: String) -> Bool {
        ["easydict", "easydictd"].contains(scheme.lowercased())
    }

    private static func matchesOCRAppURL(_ text: String) -> Bool {
        if isAppURL(text) { return true }
        let cleaned = text.removeInvisibleChar().trim()
        guard let colon = cleaned.firstIndex(of: ":"),
              isAppScheme(String(cleaned[..<colon]).trim()) else { return false }
        var index = cleaned.index(after: colon)
        for _ in 0 ..< 2 {
            while index < cleaned.endIndex, cleaned[index].isWhitespace {
                index = cleaned.index(after: index)
            }
            guard index < cleaned.endIndex, cleaned[index] == "/" else { return false }
            index = cleaned.index(after: index)
        }
        return true
    }
}
