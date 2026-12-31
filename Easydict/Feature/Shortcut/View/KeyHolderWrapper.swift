//
//  KeyHolderWrapper.swift
//  Easydict
//
//  Created by Sharker on 2024/1/2.
//  Copyright © 2024 izual. All rights reserved.
//

import AppKit
import Defaults
import KeyHolder
import Magnet
import SwiftUI

// MARK: - KeyHolderWrapper

struct KeyHolderWrapper: NSViewRepresentable {
    // MARK: Lifecycle

    init(
        shortcutType: ShortcutAction,
        shortcutConflict: Binding<ShortcutConflict?>,
        accessibilityLabel: LocalizedStringResource? = nil
    ) {
        self.type = shortcutType
        self.accessibilityLabel = accessibilityLabel ?? shortcutType.title
        _shortcutConflict = shortcutConflict
    }

    // MARK: Internal

    @Binding var shortcutConflict: ShortcutConflict?

    func makeCoordinator() -> Coordinator {
        .init(shortcutType: type, shortcutConflict: $shortcutConflict)
    }

    func makeNSView(context: Context) -> RecordView {
        let recordView = RecordView(frame: CGRect.zero)
        recordView.delegate = context.coordinator
        recordView.layer?.cornerRadius = 6.0
        recordView.layer?.masksToBounds = true
        recordView.clearButtonMode = .whenRecorded

        updateAccessibilityLabel(on: recordView)
        context.coordinator.restoreKeyCombo(recordView)
        return recordView
    }

    func updateNSView(_ nsView: RecordView, context: Context) {
        updateAccessibilityLabel(on: nsView)
    }

    // MARK: Private

    @Environment(\.locale) private var locale

    private var type: ShortcutAction
    private let accessibilityLabel: LocalizedStringResource

    private func updateAccessibilityLabel(on recordView: RecordView) {
        var resource = accessibilityLabel
        resource.locale = locale
        recordView.setAccessibilityLabel(String(localized: resource))
    }
}

// MARK: KeyHolderWrapper.Coordinator

extension KeyHolderWrapper {
    class Coordinator: NSObject, RecordViewDelegate {
        // MARK: Lifecycle

        init(
            shortcutType: ShortcutAction, shortcutConflict: Binding<ShortcutConflict?>
        ) {
            self.action = shortcutType
            _shortcutConflict = shortcutConflict
        }

        // MARK: Internal

        @Binding var shortcutConflict: ShortcutConflict?

        func recordViewShouldBeginRecording(_: KeyHolder.RecordView) -> Bool {
            AppConfiguration.shared.isRecordingSelectTextShortcutKey = true
            return true
        }

        func recordView(_: KeyHolder.RecordView, canRecordKeyCombo _: Magnet.KeyCombo) -> Bool {
            true
        }

        func recordViewDidEndRecording(_: RecordView) {
            AppConfiguration.shared.isRecordingSelectTextShortcutKey = false
        }

        func recordView(_ recordView: RecordView, didChangeKeyCombo keyCombo: KeyCombo?) {
            if let key = keyCombo {
                // Check for shortcut conflicts.
                if ShortcutManager.validateShortcut(key, excluding: action) {
                    shortcutConflict = ShortcutConflict(
                        shortcut: key.keyEquivalentModifierMaskString + key.characters,
                        owner: ShortcutManager.shared.conflictingShortcutTitle
                    )
                    recordView.clear()
                    HotKeyCenter.shared.unregisterHotKey(with: action.rawValue)
                    return
                }
            } else {
                // clear shortcut
                ShortcutManager.shared.updateMenu(action)
            }
            storeKeyCombo(with: keyCombo)
            ShortcutManager.shared.bindingGlobalShortcutAction(keyCombo: keyCombo, action: action)
        }

        /// Restore the key combo for the given record view based on the shortcut type.
        func restoreKeyCombo(_ recordView: RecordView) {
            let keyCombo = getKeyCombo()
            recordView.keyCombo = keyCombo
            ShortcutManager.shared.bindingGlobalShortcutAction(keyCombo: keyCombo, action: action)
        }

        /// Store the key combo for the shortcut type.
        func storeKeyCombo(with keyCombo: KeyCombo?) {
            setKeyCombo(keyCombo)
        }

        // MARK: Private

        private var action: ShortcutAction

        /// Mapping from ShortcutType to corresponding Defaults.Key
        private var shortcutTypeToDefaultsKey: [ShortcutAction: DefaultsKeyWrapper] {
            [
                .inputTranslate: DefaultsKeyWrapper(.inputShortcut),
                .snipTranslate: DefaultsKeyWrapper(.snipShortcut),
                .selectTranslate: DefaultsKeyWrapper(.selectionShortcut),
                .toggleAutoSelectText: DefaultsKeyWrapper(.toggleAutoSelectTextShortcut),
                .silentScreenshotOCR: DefaultsKeyWrapper(.silentScreenshotOCRShortcut),
                .showMiniWindow: DefaultsKeyWrapper(.showMiniWindowShortcut),
                .pasteboardTranslate: DefaultsKeyWrapper(.pasteboardTranslateShortcut),
                .translateAndReplace: DefaultsKeyWrapper(.translateAndReplaceShortcut),
                .polishAndReplace: DefaultsKeyWrapper(.polishAndReplaceShortcut),
                .screenshotOCR: DefaultsKeyWrapper(.screenshotOCRShortcut),
                .pasteboardOCR: DefaultsKeyWrapper(.pasteboardOCRShortcut),
                .showOCRWindow: DefaultsKeyWrapper(.showOCRWindowShortcut),
                .clearInput: DefaultsKeyWrapper(.clearInputShortcut),
                .clearAll: DefaultsKeyWrapper(.clearAllShortcut),
                .replaceNewlineWithSpace: DefaultsKeyWrapper(.replaceNewlineWithSpaceShortcut),
                .copy: DefaultsKeyWrapper(.copyShortcut),
                .copyFirstResult: DefaultsKeyWrapper(.copyFirstResultShortcut),
                .focus: DefaultsKeyWrapper(.focusShortcut),
                .play: DefaultsKeyWrapper(.playShortcut),
                .retry: DefaultsKeyWrapper(.retryShortcut),
                .toggle: DefaultsKeyWrapper(.toggleShortcut),
                .pin: DefaultsKeyWrapper(.pinShortcut),
                .hide: DefaultsKeyWrapper(.hideShortcut),
                .increaseFontSize: DefaultsKeyWrapper(.increaseFontSize),
                .decreaseFontSize: DefaultsKeyWrapper(.decreaseFontSize),
                .google: DefaultsKeyWrapper(.googleShortcut),
                .eudic: DefaultsKeyWrapper(.eudicShortcut),
                .appleDic: DefaultsKeyWrapper(.appleDictionaryShortcut),
            ]
        }

        // MARK: - Private Helper Methods

        /// Get the current key combo for the shortcut type.
        private func getKeyCombo() -> KeyCombo? {
            guard let defaultsKey = shortcutTypeToDefaultsKey[action] else { return nil }
            return defaultsKey.getValue()
        }

        /// Set the key combo for the shortcut type.
        private func setKeyCombo(_ keyCombo: KeyCombo?) {
            guard let defaultsKey = shortcutTypeToDefaultsKey[action] else { return }
            defaultsKey.setValue(keyCombo)
        }
    }
}

// MARK: - DefaultsKeyWrapper

/// A wrapper to handle type-erased access to Defaults.Key<KeyCombo?>
private struct DefaultsKeyWrapper {
    // MARK: Lifecycle

    init(_ key: Defaults.Key<KeyCombo?>) {
        self.getter = { Defaults[key] }
        self.setter = { Defaults[key] = $0 }
    }

    // MARK: Internal

    func getValue() -> KeyCombo? {
        getter()
    }

    func setValue(_ value: KeyCombo?) {
        setter(value)
    }

    // MARK: Private

    private let getter: () -> KeyCombo?
    private let setter: (KeyCombo?) -> ()
}
