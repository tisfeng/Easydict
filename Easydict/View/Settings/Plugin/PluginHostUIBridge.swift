//
//  PluginHostUIBridge.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - PluginHostUIBridge

/// Bridges Phase 2/3 plugin host UI notifications (`showToast`, `showText`, `ui.query`)
/// from `PluginHostCapabilities` into Easydict's native macOS UI.
@MainActor
final class PluginHostUIBridge {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    static let shared = PluginHostUIBridge()

    func start() {
        guard !isStarted else { return }
        isStarted = true

        NotificationCenter.default
            .publisher(for: .pluginShowToast)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleShowToast(notification)
            }
            .store(in: &subscriptions)

        NotificationCenter.default
            .publisher(for: .pluginShowText)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleShowText(notification)
            }
            .store(in: &subscriptions)

        NotificationCenter.default
            .publisher(for: .pluginTriggerQuery)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                self?.handleTriggerQuery(notification)
            }
            .store(in: &subscriptions)
    }

    func presentTextWindow(title: String?, text: String) {
        let resolvedTitle: String = if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title
        } else {
            I18nHelper.localizedString("plugin.ui.text_window.default_title")
        }

        let contentView = PluginTextPresentationView(
            title: resolvedTitle,
            text: text,
            onClose: { [weak self] in
                self?.textWindow?.close()
            }
        )
        .appLanguage()

        let hostingController = NSHostingController(rootView: contentView)

        let window: NSWindow
        if let existing = textWindow {
            window = existing
            window.contentViewController = hostingController
            window.title = resolvedTitle
        } else {
            let newWindow = NSWindow(
                contentRect: clampedTextWindowFrame(),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            newWindow.title = resolvedTitle
            newWindow.isReleasedWhenClosed = false
            newWindow.minSize = NSSize(width: 380, height: 240)
            newWindow.contentViewController = hostingController
            newWindow.center()
            textWindow = newWindow
            window = newWindow
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Private

    private var isStarted = false
    private var subscriptions = Set<AnyCancellable>()
    private var textWindow: NSWindow?

    private func handleShowToast(_ notification: Notification) {
        guard let rawMessage = notification.userInfo?[UserInfoKey.pluginToastMessage] as? String else {
            return
        }
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        AppToast.banner(message, kind: .info)
    }

    private func handleShowText(_ notification: Notification) {
        guard let text = notification.userInfo?[UserInfoKey.pluginTextContent] as? String else {
            return
        }
        let title = notification.userInfo?[UserInfoKey.pluginTextTitle] as? String
        presentTextWindow(title: title, text: text)
    }

    private func handleTriggerQuery(_ notification: Notification) {
        guard let rawText = notification.userInfo?[UserInfoKey.pluginQueryText] as? String else {
            return
        }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let fromCode = (notification.userInfo?[UserInfoKey.pluginQueryFrom] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let toCode = (notification.userInfo?[UserInfoKey.pluginQueryTo] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let windowManager = QueryWindowManager.shared
        if let activeWindow = windowManager.floatingWindow {
            applyLanguageOverrides(fromCode: fromCode, toCode: toCode, to: activeWindow.controller.session.model)
            activeWindow.controller.updateQueryTextAndParagraphStyle(text, actionType: .invokeQuery)
            activeWindow.controller.startQueryText(text, actionType: .invokeQuery)
            windowManager.focus(activeWindow)
        } else {
            let targetType = AppConfiguration.shared.shortcutSelectTranslateWindowType
            if let window = windowManager.window(with: targetType) {
                applyLanguageOverrides(fromCode: fromCode, toCode: toCode, to: window.controller.session.model)
            }
            windowManager.showFloating(
                targetType,
                queryText: text,
                autoQuery: true,
                actionType: .invokeQuery
            )
        }
    }

    private func applyLanguageOverrides(fromCode: String?, toCode: String?, to model: QueryModel) {
        if let fromCode, !fromCode.isEmpty {
            model.userSourceLanguage = PluginResultMapper.defaultLanguageResolver(fromCode)
        }
        if let toCode, !toCode.isEmpty {
            let resolvedTo = PluginResultMapper.defaultLanguageResolver(toCode)
            if resolvedTo != .auto {
                model.userTargetLanguage = resolvedTo
            }
        }
    }

    private func clampedTextWindowFrame() -> NSRect {
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(560, max(380, visibleFrame.width - 80))
        let height = min(420, max(240, visibleFrame.height - 120))
        return NSRect(x: 0, y: 0, width: width, height: height)
    }
}

// MARK: - PluginTextPresentationView

private struct PluginTextPresentationView: View {
    let title: String
    let text: String
    let onClose: () -> ()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                Text(verbatim: text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }

            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button {
                    text.copyToPasteboard()
                    AppToast.showCopied()
                } label: {
                    Label("shortcut.copy", systemSymbol: .docOnDoc)
                }

                Button("setting.sheet.done") {
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 380, idealWidth: 520, minHeight: 240, idealHeight: 380)
        .onExitCommand {
            onClose()
        }
    }
}
