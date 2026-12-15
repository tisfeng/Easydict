//
//  AppDelegate.swift
//  Easydict
//
//  Created by tisfeng on 2022/10/30.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // MARK: Internal

    func applicationDidFinishLaunching(_ notification: Notification) {
        logInfo("程序启动")
        ShortcutManager.shared.setupShortcut()
        QueryWindowManager.shared.showMainWindowIfNeeded()
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        DarkModeManager.shared.updateDarkMode(MyConfiguration.shared.appearance)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(vocabularyNotebookWriteFailed(_:)),
            name: .vocabularyNotebookWriteFailed,
            object: nil
        )
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        QueryWindowManager.shared.showMainWindowIfNeeded()
        return true
    }

    // MARK: Private

    @objc
    private func handleURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let query = QueryURL.text(from: rawURL) else { return }
        QueryWindowManager.shared.showFloating(
            MyConfiguration.shared.shortcutSelectTranslateWindowType, queryText: query, autoQuery: true,
            actionType: .invokeQuery
        )
    }

    @objc
    nonisolated private func vocabularyNotebookWriteFailed(_ notification: Notification) {
        let directory = notification.userInfo?[UserInfoKey.vocabularyNotebookDirectory] as? String
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "vocabulary_notebook.write_failed_message")
            alert.informativeText = directory ?? ""
            alert.addButton(withTitle: String(localized: "ok"))
            alert.runModal()
        }
    }
}

// MARK: - QueryURL

/// External Apple events are always queries. Only the input editor can execute configuration commands.
enum QueryURL {
    static func text(from rawURL: String) -> String? {
        guard let separator = rawURL.range(of: "://"),
              ["easydict", "easydictd"].contains(rawURL[..<separator.lowerBound].lowercased()) else { return nil }

        // PopClip can supply unescaped ampersands, hashes, slashes and even literal percent signs.
        // Keep the entire text payload and decode it only once, including in the legacy direct form.
        let payload = rawURL[separator.upperBound...]
        let prefix = "query?text="
        let text = payload.hasPrefix(prefix) ? payload.dropFirst(prefix.count) : payload
        // The original router treated a literal "+" as a space. Encoded plus signs are data.
        let encoded = text.replacingOccurrences(of: "+", with: " ")
        let query = (encoded.removingPercentEncoding ?? encoded).removeInvisibleChar().trim()
        // Do not pass nested configuration URLs into the input editor's command handler.
        if let scheme = URLComponents(string: query)?.scheme?.lowercased(), ["easydict", "easydictd"].contains(scheme) {
            return nil
        }
        return query
    }
}
