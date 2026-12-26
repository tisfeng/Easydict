//
//  SystemUtility.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/30.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import AXSwift
import Carbon
import Defaults
import Foundation
import SelectedTextKit

// MARK: - PasteboardSelectionCapture

/// Serializes pasteboard-backed force-copy operations and yields clipboard ownership
/// whenever a real user copy shortcut overlaps the backup -> copy -> poll -> restore window.
@MainActor
final class PasteboardSelectionCapture {
    // MARK: Lifecycle

    init(
        pasteboard: NSPasteboard = .general,
        pollingIntervalNanoseconds: UInt64 = 5_000_000,
        pollingTimeoutProvider: @escaping @MainActor () -> TimeInterval = PasteboardSelectionCapture
            .defaultPollingTimeout,
        physicalUserCopyActive: @escaping @MainActor () -> Bool = PasteboardSelectionCapture
            .isPhysicalUserCopyKeyActive
    ) {
        self.pasteboard = pasteboard
        self.pollingIntervalNanoseconds = pollingIntervalNanoseconds
        self.pollingTimeoutProvider = pollingTimeoutProvider
        self.physicalUserCopyActive = physicalUserCopyActive
    }

    // MARK: Internal

    static let shared = PasteboardSelectionCapture()

    /// Marks the active capture as interrupted by a real user copy shortcut so it
    /// stops polling immediately and skips restoring the pre-copy backup.
    func notifyUserCopyObserved() {
        guard activeCaptureID != nil else { return }
        userCopyObservedForActiveCapture = true
        activeWaitTask?.cancel()
    }

    /// Captures selected text written to the pasteboard by `action`, restoring the original
    /// pasteboard contents only when no user copy shortcut or concurrent external write occurred.
    func captureText(
        isSimulatedShortcut: Bool = false,
        afterPerform action: @escaping @MainActor () throws -> ()
    ) async
        -> String? {
        guard !Task.isCancelled else { return nil }

        nextCaptureID &+= 1
        let captureID = nextCaptureID

        let previousTask = lastCaptureTask
        activeWaitTask?.cancel()
        previousTask?.cancel()

        let currentTask = Task<String?, Never> { @MainActor in
            if let previousTask {
                _ = await previousTask.value
            }
            guard !Task.isCancelled else { return nil }
            return await self.performCapture(
                captureID: captureID,
                isSimulatedShortcut: isSimulatedShortcut,
                afterPerform: action
            )
        }
        lastCaptureTask = currentTask

        return await withTaskCancellationHandler {
            let result = await currentTask.value
            if lastCaptureTask == currentTask {
                lastCaptureTask = nil
            }
            return result
        } onCancel: {
            currentTask.cancel()
            Task { @MainActor in
                if self.activeCaptureID == captureID {
                    self.activeWaitTask?.cancel()
                }
            }
        }
    }

    // MARK: Private

    private enum PollingTimeout {
        static let `default`: TimeInterval = 0.2
        static let safari: TimeInterval = 0.4
    }

    private let pasteboard: NSPasteboard
    private let pollingIntervalNanoseconds: UInt64
    private let pollingTimeoutProvider: @MainActor () -> TimeInterval
    private let physicalUserCopyActive: @MainActor () -> Bool

    private var nextCaptureID: UInt64 = 0
    private var activeCaptureID: UInt64?
    private var lastCaptureTask: Task<String?, Never>?
    private var activeWaitTask: Task<(), Never>?
    private var userCopyObservedForActiveCapture = false

    private static func defaultPollingTimeout() -> TimeInterval {
        let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return frontmostBundleID == AppBundleIDs.safari ? PollingTimeout.safari : PollingTimeout.default
    }

    private static func isPhysicalUserCopyKeyActive() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        guard flags.contains(.maskCommand) else { return false }
        return CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_ANSI_C))
            || CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_ANSI_X))
    }

    private static func isEffectivelyEmpty(_ pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types, !types.isEmpty else { return true }
        guard types.count == 1, types.contains(.string) else { return false }
        return pasteboard.string.isEmpty
    }

    private func performCapture(
        captureID: UInt64,
        isSimulatedShortcut: Bool,
        afterPerform action: @MainActor () throws -> ()
    ) async
        -> String? {
        activeCaptureID = captureID
        userCopyObservedForActiveCapture = false
        defer {
            if activeCaptureID == captureID {
                activeCaptureID = nil
                activeWaitTask = nil
                userCopyObservedForActiveCapture = false
            }
        }

        // Sample changeCount before backupItems() so writes arriving during cross-process
        // promised-data IPC invalidate the snapshot instead of being overwritten later.
        let countBeforeBackup = pasteboard.changeCount
        let savedItems = pasteboard.backupItems()
        guard !Task.isCancelled,
              !userCopyObservedForActiveCapture,
              pasteboard.changeCount == countBeforeBackup
        else {
            logInfo("Abort force copy: pasteboard changed or cancelled during backup")
            return nil
        }

        let initialChangeCount = countBeforeBackup
        var lastObservedChangeCount = initialChangeCount
        var newContent: String?

        do {
            try action()
        } catch {
            logError("Failed to execute force-copy trigger action: \(error)")
            return nil
        }

        let deadline = ProcessInfo.processInfo.systemUptime + pollingTimeoutProvider()
        while ProcessInfo.processInfo.systemUptime < deadline {
            if Task.isCancelled || userCopyObservedForActiveCapture {
                break
            }

            let currentCount = pasteboard.changeCount
            if currentCount != initialChangeCount {
                let text = pasteboard.string
                if !text.isEmpty {
                    newContent = text
                    lastObservedChangeCount = currentCount
                    break
                }
            }

            let waitTask = Task<(), Never> {
                _ = try? await Task.sleep(nanoseconds: pollingIntervalNanoseconds)
            }
            activeWaitTask = waitTask
            await waitTask.value
            if activeWaitTask == waitTask {
                activeWaitTask = nil
            }
        }

        if newContent == nil, !userCopyObservedForActiveCapture {
            let currentCount = pasteboard.changeCount
            if currentCount != initialChangeCount {
                let text = pasteboard.string
                if !text.isEmpty {
                    newContent = text
                    lastObservedChangeCount = currentCount
                }
            }
        }

        let userCopied = userCopyObservedForActiveCapture
            || (!isSimulatedShortcut && physicalUserCopyActive())
        if userCopied {
            logInfo("Skip restoring pasteboard: user copy shortcut detected during force copy")
            return nil
        }

        let shouldRestore: Bool
        if lastObservedChangeCount != initialChangeCount,
           pasteboard.changeCount == lastObservedChangeCount {
            shouldRestore = true
        } else if pasteboard.changeCount != initialChangeCount,
                  Self.isEffectivelyEmpty(pasteboard) {
            logInfo("Restore pasteboard: changed by action but left effectively empty")
            shouldRestore = true
        } else {
            logInfo("Skip restoring pasteboard: unchanged or changed by others")
            shouldRestore = false
        }

        if shouldRestore {
            pasteboard.restoreItems(savedItems)
        }

        return Task.isCancelled ? nil : newContent
    }
}

// MARK: - SystemUtility

class SystemUtility {
    // MARK: Public

    public func getSelectedText(strategy: TextStrategy) async throws -> String? {
        switch strategy {
        case .menuAction:
            try await getSelectedTextByMenuActionSafely()
        case .shortcut:
            try await getSelectedTextByShortcutSafely()
        case .accessibility, .appleScript, .auto:
            try await selectedTextManager.getSelectedText(strategy: strategy)
        }
    }

    // MARK: Internal

    static let shared = SystemUtility()

    let axManager = AXManager.shared
    let pasteboardManager = PasteboardManager.shared
    let selectedTextManager = SelectedTextManager.shared

    /// Bundle identifiers of apps that should use the "Paste menu item enabled" heuristic
    /// when the focused text field element cannot be reliably determined via Accessibility APIs.
    var bundleIDAllowListForPasteMenuCheck: Set<String> = [AppBundleIDs.weChat]

    /// Bundle identifiers of apps allowed to bypass focused element checks for selectable text.
    /// Useful when focused UI element cannot be reliably determined via Accessibility APIs,
    /// e.g. Sublime Text's focused element role is AXWindow, but its selection can still be
    /// obtained by force-get (simulated copy).
    var bundleIDAllowListForSelectableTextCheck: Set<String> = [
        AppBundleIDs.weChat,
        AppBundleIDs.sublimeText,
        AppBundleIDs.zenBrowser,
    ]

    /// Get selected text from current focused application.
    ///
    /// - Note: Just a wrapper of EZEventMonitor's getSelectedText method.
    func getSelectedText() async -> String? {
        await EventMonitor.shared.getSelectedText()
    }

    /// Select all text using the specified operation set.
    ///
    /// TODO: Refactor the nested function to avoid code duplication with insertText
    func selectAll(using strategies: [TextStrategy]) async {
        logInfo("Select all using operation set: \(strategies)")

        func selectAllInNonBrowser() async {
            if strategies.contains(.menuAction) {
                await selectAllByMenuAction()
            } else if strategies.contains(.shortcut) {
                await selectAllByShortcut()
            } else if strategies.contains(.accessibility) {
                selectAllByAX()
            }
        }

        if strategies.contains(.appleScript) {
            do {
                try await selectAllByAppleScript()
            } catch {
                logError("Select all by AppleScript failed: \(error), fallback to other methods")
                await selectAllInNonBrowser()
            }
        } else {
            await selectAllInNonBrowser()
        }
    }

    /// Insert text using the specified operation set.
    ///
    /// - Parameters:
    ///   - text: The text to insert
    ///   - strategies: The text strategies to use, in order of preference
    ///
    /// - Important: This function may be called many times in streaming mode,
    ///              so we pass the strategies array each time to avoid recomputation.
    func insertText(_ text: String, using strategies: [TextStrategy]) async {
        func insertTextInNonBrowser() async {
            if strategies.contains(.menuAction) {
                await insertTextByMenuAction(text)
            } else if strategies.contains(.shortcut) {
                await insertTextByShortcut(text)
            } else if strategies.contains(.accessibility) {
                insertTextByAX(text)
            }
        }

        if strategies.contains(.appleScript) {
            do {
                try await insertTextByAppleScript(text)
            } catch {
                logError("Insert text by AppleScript failed: \(error), fallback to other methods")
                await insertTextInNonBrowser()
            }
        } else {
            await insertTextInNonBrowser()
        }
    }

    /// Insert text into the currently focused text field.
    ///
    /// - Note: This method determines the best strategy to use based on the current context
    ///         and user preferences. It may use AppleScript, Accessibility APIs, menu actions,
    ///         or keyboard shortcuts as needed.
    func insertText(_ text: String) async {
        let strategies = await textStrategies()
        await insertText(text, using: strategies)
    }

    // MARK: - Text Strategies

    /// Get text strategies for current focused element
    func textStrategies(enableSelectAll: Bool = false) async -> [TextStrategy] {
        let elementInfo = await focusedElementInfo(enableSelectAll: enableSelectAll)
        return textStrategies(for: elementInfo)
    }

    /// Determine the appropriate text strategy set based on the focused element info and user settings
    func textStrategies(for elementInfo: FocusedElementInfo) -> [TextStrategy] {
        let isSupportedAX = elementInfo.isSupportedAXElement
        let enableCompatibilityMode = Defaults[.enableCompatibilityReplace]

        let isBrowser = AppleScriptTask.isBrowserSupportingAppleScript(frontmostAppBundleID)
        let preferAppleScriptAPI = Defaults[.preferAppleScriptAPI]
        let shouldUseAppleScript = isBrowser && preferAppleScriptAPI

        return textStrategies(
            shouldUseAppleScript: shouldUseAppleScript,
            enableCompatibilityMode: enableCompatibilityMode,
            isSupportedAX: isSupportedAX
        )
    }

    // MARK: - Focused Element Info

    func focusedElementInfo(enableSelectAll: Bool = false) async -> FocusedElementInfo {
        var elementInfo = await fetchFocusedElementInfo()
        logInfo("Focused Element Info: \(elementInfo)")

        let selectedText = elementInfo.selectedText ?? ""

        // Only auto-select all text option when enabled and no selected text
        if enableSelectAll, selectedText.isEmpty {
            elementInfo = await processAutoAllTextSelection(for: elementInfo)
            logInfo("Element Info after Auto-Selection: \(elementInfo)")
        }
        return elementInfo
    }

    // MARK: Private

    private static func postSimulatedCopyShortcut() {
        let source = CGEventSource(stateID: .privateState)
        let tag = PopButtonController.simulatedCopyEventUserData
        for keyDown in [true, false] {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: CGKeyCode(kVK_ANSI_C),
                keyDown: keyDown
            ) else { continue }
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            event.post(tap: .cghidEventTap)
        }
    }

    @MainActor
    private func getSelectedTextByMenuActionSafely() async throws -> String? {
        let copyItem = try axManager.findEnabledMenuItem(.copy)
        guard !Task.isCancelled else { return nil }
        return await PasteboardSelectionCapture.shared.captureText {
            try copyItem.performAction(.press)
        }
    }

    private func getSelectedTextByShortcutSafely() async throws -> String? {
        guard !Task.isCancelled else { return nil }
        guard AXIsProcessTrustedWithOptions([
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
        ] as CFDictionary) else {
            throw AXError.apiDisabled
        }

        return try await AppleScriptManager.shared.withMutedAlertVolume {
            guard !Task.isCancelled else { return nil }
            return await PasteboardSelectionCapture.shared.captureText(isSimulatedShortcut: true) {
                Self.postSimulatedCopyShortcut()
            }
        }
    }

    /// Get text strategies based on user preferences and system capabilities
    private func textStrategies(
        shouldUseAppleScript: Bool,
        enableCompatibilityMode: Bool,
        isSupportedAX: Bool
    )
        -> [TextStrategy] {
        var strategies: [TextStrategy] = []
        if shouldUseAppleScript {
            strategies.append(.appleScript)
        }
        if isSupportedAX {
            strategies.append(.accessibility)
        }
        if enableCompatibilityMode {
            strategies.append(.menuAction)
            strategies.append(.shortcut)
        }
        return strategies
    }

    /// Fetch comprehensive information from current focused element
    ///
    /// - Returns: FocusedElementInfo containing text, range, and selected text. Returns empty info when unavailable.
    private func fetchFocusedElementInfo() async -> FocusedElementInfo {
        do {
            guard let element = try frontmostAppElement?.focusedUIElement() else {
                logInfo("No focused UI element found: \(String(describing: frontmostAppElement))")
                return .empty
            }

            let roleValue = try? element.roleValue()
            let fullText: String? = try? element.value()
            let selectedRange: CFRange? = try? element.selectedTextRange()
            let selectedText = await getSelectedText()

            return FocusedElementInfo(
                fullText: fullText,
                selectedRange: selectedRange,
                selectedText: selectedText,
                roleValue: roleValue
            )
        } catch {
            logError("Error getting focused UI element info: \(error)")
            return .empty
        }
    }

    /// Process automatic all text selection based on user settings and return updated element info
    ///
    /// - Parameter elementInfo: Information about the current focused element
    /// - Returns: Updated FocusedElementInfo after processing auto-selection.
    private func processAutoAllTextSelection(for elementInfo: FocusedElementInfo) async
        -> FocusedElementInfo {
        guard elementInfo.isTextInputField else {
            return elementInfo
        }

        let textStrategy = textStrategies(for: elementInfo)
        await selectAll(using: textStrategy)

        logInfo("Auto-selected all text content in field")

        return await fetchFocusedElementInfo()
    }
}
