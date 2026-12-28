//
//  PopButtonController.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/23.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Carbon
import Foundation

// MARK: - PopButtonController

/// Controls the visibility lifecycle for the pop button.
final class PopButtonController {
    // MARK: Internal

    var dismissHandler: (() -> ())?

    var lastEvent: NSEvent?

    var isPopButtonVisible = false {
        didSet { mouseMovedThrottleGate.reset() }
    }

    func resetScrollState() {
        movedY = 0
    }

    func handleScrollWheel(_ event: NSEvent) {
        guard isPopButtonVisible else { return }
        movedY += event.scrollingDeltaY
        if abs(movedY) > Constants.maxScrollDelta {
            dismissHandler?()
        }
    }

    func handleMouseMoved(in window: NSPanel?) {
        guard isPopButtonVisible, mouseMovedThrottleGate.shouldAllow() else { return }
        guard let frame = window?.frame else {
            dismissHandler?()
            return
        }
        let location = NSEvent.mouseLocation
        let dx = location.x - frame.midX
        let dy = location.y - frame.midY
        if dx * dx + dy * dy > Constants.expandedRadius * Constants.expandedRadius {
            dismissHandler?()
        }
    }

    func shouldIgnoreDismiss() -> Bool {
        guard let event = lastEvent else { return false }
        return isCmdCEvent(event)
    }

    func shouldShowAutoQueryIcon(for text: String) -> Bool {
        let config = AppConfiguration.shared
        let minLength = max(0, min(50, config.autoShowQueryIconMinTextLength))
        guard text.count >= minLength else {
            logInfo("text length \(text.count) < minLength \(minLength), do not show auto query icon")
            return false
        }

        let excludedLanguages = config.autoShowQueryIconExcludedLanguages
        guard !excludedLanguages.isEmpty else { return true }

        let detectedLanguage = languageDetector.detectLanguage(text: text)
        let shouldShowAutoQueryIcon = !excludedLanguages.contains(detectedLanguage)
        logInfo(
            "detected language: \(detectedLanguage), shouldShowAutoQueryIcon: \(shouldShowAutoQueryIcon)"
        )

        return shouldShowAutoQueryIcon
    }

    /// Determines whether a key combination should dismiss the pop button.
    func shouldDismissForKeyCombination(
        keyCode: Int,
        modifierFlags: NSEvent.ModifierFlags
    )
        -> Bool {
        guard isPopButtonVisible else { return false }
        let supportedModifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control, .function]
        guard !modifierFlags.isDisjoint(with: supportedModifiers) else { return false }
        guard isModifierKeyCode(keyCode) == false else { return false }
        return true
    }

    func scheduleDismissal() {
        cancelDismissal()
        let workItem = DispatchWorkItem { [weak self] in
            self?.pendingDismissWorkItem = nil
            self?.dismissHandler?()
        }
        pendingDismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.dismissDelay, execute: workItem)
    }

    func cancelDismissal() {
        pendingDismissWorkItem?.cancel()
        pendingDismissWorkItem = nil
    }

    // MARK: Private

    private enum Constants {
        static let expandedRadius: CGFloat = 120
        static let mouseMovedThrottleInterval: TimeInterval = 0.1
        static let dismissDelay: TimeInterval = 0.1
        static let maxScrollDelta: CGFloat = 80
    }

    private let languageDetector = AppleLanguageDetector()
    private var pendingDismissWorkItem: DispatchWorkItem?
    private var mouseMovedThrottleGate = ThrottleGate(interval: Constants.mouseMovedThrottleInterval)
    private var movedY: CGFloat = 0

    /// Checks whether the key code belongs to a modifier key.
    private func isModifierKeyCode(_ keyCode: Int) -> Bool {
        let modifierKeyCodes: Set<Int> = [
            Int(kVK_Command),
            Int(kVK_RightCommand),
            Int(kVK_Shift),
            Int(kVK_RightShift),
            Int(kVK_Option),
            Int(kVK_RightOption),
            Int(kVK_Control),
            Int(kVK_RightControl),
            Int(kVK_Function),
        ]
        return modifierKeyCodes.contains(keyCode)
    }

    private func isCmdCEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp else {
            return false
        }
        let isCmdPressed = event.modifierFlags.contains(.command)
        let isCPressed = event.keyCode == kVK_ANSI_C
        return isCmdPressed && isCPressed
    }
}
