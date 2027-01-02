//
//  ShortcutAction.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/25.
//  Copyright © 2025 izual. All rights reserved.
//

import Defaults
import Foundation
import Magnet
import SFSafeSymbols

// MARK: - ShortcutAction

/// Enum representing different application actions that can be triggered by shortcuts
public enum ShortcutAction: String, Identifiable, CaseIterable {
    // Global shortcuts
    case inputTranslate
    case snipTranslate
    case selectTranslate
    case toggleAutoSelectText
    case showMiniWindow
    case pasteboardTranslate
    case polishAndReplace
    case translateAndReplace
    case silentScreenshotOCR

    // OCR specific shortcuts
    case screenshotOCR
    case pasteboardOCR
    case showOCRWindow

    // In App shortcuts
    case clearInput
    case clearAll
    case toggleAppendMode
    case replaceNewlineWithSpace
    case copy
    case copyFirstResult
    case focus
    case play
    case retry
    case toggle
    case pin
    case hide
    case increaseFontSize
    case decreaseFontSize
    case google
    case eudic
    case appleDic

    // MARK: Public

    public var id: String { rawValue }
}

extension ShortcutAction {
    /// All global shortcut actions (system-wide hotkeys)
    static let globalActions: [ShortcutAction] = [
        .inputTranslate,
        .snipTranslate,
        .selectTranslate,
        .toggleAutoSelectText,
        .showMiniWindow,
        .pasteboardTranslate,
        .polishAndReplace,
        .translateAndReplace,
        .silentScreenshotOCR,
        .screenshotOCR,
        .pasteboardOCR,
        .showOCRWindow,
    ]

    /// All app-specific shortcut actions (only active when app is focused)
    static var appActions: [ShortcutAction] {
        allCases.filter { !globalActions.contains($0) }
    }

    /// Whether this action is a global shortcut (system-wide hotkey)
    var isGlobal: Bool {
        Self.globalActions.contains(self)
    }

    /// Get configuration for the shortcut type
    var configuration: ActionConfiguration {
        Self.configurations[self]
            ?? .init(
                title: "shortcut.title",
                icon: .questionmark,
                defaultsKey: nil,
                action: {}
            )
    }

    var title: LocalizedStringResource {
        // The window shortcut follows the mouse selection preference, even after shortcuts are cached.
        if self == .showMiniWindow, Defaults[.mouseSelectTranslateWindowType] == .fixed {
            return "menubar.toggle_floating_window"
        }
        return configuration.title
    }

    var icon: SFSymbol {
        configuration.icon
    }

    @MainActor
    func executeAction() {
        Task {
            await configuration.action()
        }
    }

    /// Get the Defaults.Key for this shortcut action
    var defaultsKey: Defaults.Key<KeyCombo?>? {
        configuration.defaultsKey
    }
}

// MARK: - ShortcutAction Configurations

extension ShortcutAction {
    /// Static configurations for all shortcut types
    fileprivate static let configurations: [ShortcutAction: ActionConfiguration] = {
        [
            // Global shortcuts
            .inputTranslate: .init(
                title: "menubar.input_translate",
                icon: .keyboard,
                defaultsKey: .inputShortcut,
                action: { QueryWindowManager.shared.inputTranslate() }
            ),
            .snipTranslate: .init(
                title: "menubar.screenshot_translate",
                icon: .cameraViewfinder,
                defaultsKey: .snipShortcut,
                action: { QueryWindowManager.shared.capture(.translate) }
            ),
            .selectTranslate: .init(
                title: "menubar.selection_translate",
                icon: .highlighter,
                defaultsKey: .selectionShortcut,
                action: { QueryWindowManager.shared.selectTextTranslate() }
            ),
            .toggleAutoSelectText: .init(
                title: "shortcut.toggle_auto_select_text",
                icon: .cursorarrowRays,
                defaultsKey: .toggleAutoSelectTextShortcut,
                action: {
                    let isOn = !Defaults[.autoShowQueryIcon]
                    Defaults[.autoShowQueryIcon] = isOn
                    let message = isOn
                        ? String(localized: "shortcut.auto_select_text.on", bundle: I18nHelper.shared.localizedBundle)
                        : String(localized: "shortcut.auto_select_text.off", bundle: I18nHelper.shared.localizedBundle)
                    AppToast.banner(message, kind: .info)
                }
            ),
            .toggleAppendMode: .init(
                title: "shortcut.append_mode.action.title",
                icon: .textBadgePlus,
                defaultsKey: .toggleAppendModeShortcut,
                action: {
                    let isOn = !Defaults[.enableAppendMode]
                    Defaults[.enableAppendMode] = isOn
                    let message = isOn
                        ? String(localized: "shortcut.append_mode.toast.on", bundle: I18nHelper.shared.localizedBundle)
                        : String(localized: "shortcut.append_mode.toast.off", bundle: I18nHelper.shared.localizedBundle)
                    AppToast.banner(message, kind: .info)
                }
            ),
            .silentScreenshotOCR: .init(
                title: "menubar.silent_screenshot_ocr",
                icon: .cameraMeteringSpot,
                defaultsKey: .silentScreenshotOCRShortcut,
                action: { QueryWindowManager.shared.capture(.copy) }
            ),
            .pasteboardTranslate: .init(
                title: "menubar.pasteboard_translate",
                icon: .docOnClipboard,
                defaultsKey: .pasteboardTranslateShortcut,
                action: { QueryWindowManager.shared.pasteboardTranslate(.fixed) }
            ),
            .polishAndReplace: .init(
                title: "menubar.polish_and_replace",
                icon: .wandAndStars,
                defaultsKey: .polishAndReplaceShortcut,
                action: { await ActionManager.shared.polishAndReplace() }
            ),
            .translateAndReplace: .init(
                title: "menubar.translate_and_replace",
                icon: .arrowLeftArrowRightSquare,
                defaultsKey: .translateAndReplaceShortcut,
                action: { await ActionManager.shared.translateAndReplace() }
            ),
            .showMiniWindow: .init(
                title: "menubar.show_mini_window",
                icon: .dockRectangle,
                defaultsKey: .showMiniWindowShortcut,
                action: { QueryWindowManager.shared.showMiniFloatingWindow() }
            ),

            // OCR specific shortcuts
            .screenshotOCR: .init(
                title: "menubar.screenshot_ocr",
                icon: .cameraMeteringMultispot,
                defaultsKey: .screenshotOCRShortcut,
                action: { QueryWindowManager.shared.capture(.preview) }
            ),
            .pasteboardOCR: .init(
                title: "menubar.pasteboard_ocr",
                icon: .listClipboard,
                defaultsKey: .pasteboardOCRShortcut,
                action: { AppleOCREngine().pasteboardOCR() }
            ),
            .showOCRWindow: .init(
                title: "menubar.show_ocr_window",
                icon: .textAndCommandMacwindow,
                defaultsKey: .showOCRWindowShortcut,
                action: { OCRWindowManager.shared.showWindow() }
            ),

            // In App shortcuts
            .clearInput: .init(
                title: "shortcut.clear_input",
                icon: .deleteBackward,
                defaultsKey: .clearInputShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.clearInput() }
            ),
            .clearAll: .init(
                title: "shortcut.clear_all",
                icon: .clearFill,
                defaultsKey: .clearAllShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.clearAll() }
            ),
            .replaceNewlineWithSpace: .init(
                title: "query.replace_newline_with_space",
                icon: .textformatAlt,
                defaultsKey: .replaceNewlineWithSpaceShortcut,
                action: {
                    QueryWindowManager.shared.floatingWindow?.controller.receiveTitlebarAction(.replaceNewlineWithSpace)
                }
            ),
            .copy: .init(
                title: "shortcut.copy",
                icon: .docOnDoc,
                defaultsKey: .copyShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.copyQueryText() }
            ),
            .copyFirstResult: .init(
                title: "shortcut.copy_first_translated_text",
                icon: .docOnClipboard,
                defaultsKey: .copyFirstResultShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.copyFirstTranslatedText() }
            ),
            .focus: .init(
                title: "shortcut.focus",
                icon: .cursorarrowRays,
                defaultsKey: .focusShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.focusInputTextView() }
            ),
            .play: .init(
                title: "shortcut.play",
                icon: .playFill,
                defaultsKey: .playShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.togglePlayQueryText() }
            ),
            .retry: .init(
                title: "common.retry",
                icon: .arrowClockwise,
                defaultsKey: .retryShortcut,
                action: { QueryWindowManager.shared.retry() }
            ),
            .toggle: .init(
                title: "query.toggle_languages",
                icon: .arrowLeftArrowRight,
                defaultsKey: .toggleShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.controller.toggleTranslationLanguages() }
            ),
            .pin: .init(
                title: "query.pin",
                icon: .pin,
                defaultsKey: .pinShortcut,
                action: { QueryWindowManager.shared.floatingWindow?.isPinned.toggle() }
            ),
            .hide: .init(
                title: "common.hide",
                icon: .eyeSlash,
                defaultsKey: .hideShortcut,
                action: { QueryWindowManager.shared.closeWindowOrExitScreenshot() }
            ),
            .increaseFontSize: .init(
                title: "shortcut.increase_font",
                icon: .textformatAlt,
                defaultsKey: .increaseFontSize,
                action: {
                    if AppConfiguration.shared.fontSizeIndex < AppConfiguration.shared.fontSizes.count - 1 {
                        AppConfiguration.shared.fontSizeIndex += 1
                    }
                }
            ),
            .decreaseFontSize: .init(
                title: "shortcut.decrease_font",
                icon: .textformatAlt,
                defaultsKey: .decreaseFontSize,
                action: {
                    if AppConfiguration.shared.fontSizeIndex > 0 {
                        AppConfiguration.shared.fontSizeIndex -= 1
                    }
                }
            ),
            .google: .init(
                title: "query.open_in_google",
                icon: .magnifyingglass,
                defaultsKey: .googleShortcut,
                action: {
                    OpenLinkButton.open(OpenLinkButton.google, in: QueryWindowManager.shared.floatingWindow)
                }
            ),
            .eudic: .init(
                title: "query.open_in_eudic",
                icon: .bookClosed,
                defaultsKey: .eudicShortcut,
                action: {
                    OpenLinkButton.open(OpenLinkButton.eudic, in: QueryWindowManager.shared.floatingWindow)
                }
            ),
            .appleDic: .init(
                title: "query.open_in_apple_dictionary",
                icon: .book,
                defaultsKey: .appleDictionaryShortcut,
                action: {
                    OpenLinkButton.open(OpenLinkButton.dictionary, in: QueryWindowManager.shared.floatingWindow)
                }
            ),
        ]
    }()
}

// MARK: - ActionConfiguration

/// Configuration for shortcut types including icon, title, action, and defaults key
struct ActionConfiguration {
    // MARK: Lifecycle

    init(
        title: LocalizedStringResource,
        icon: SFSymbol,
        defaultsKey: Defaults.Key<KeyCombo?>? = nil,
        action: @MainActor @escaping () async -> ()
    ) {
        self.title = title
        self.icon = icon
        self.defaultsKey = defaultsKey
        self.action = action
    }

    // MARK: Internal

    let title: LocalizedStringResource
    let icon: SFSymbol
    let defaultsKey: Defaults.Key<KeyCombo?>?
    let action: @MainActor () async -> ()
}
