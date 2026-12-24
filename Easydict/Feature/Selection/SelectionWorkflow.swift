//
//  SelectionWorkflow.swift
//  Easydict
//
//  Created by tisfeng on 2025/xx/xx.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation
import os

// MARK: - SelectionWorkflow

/// Orchestrates strategies for obtaining selected text.
final class SelectionWorkflow {
    // MARK: Internal

    var contextProvider: AppContextProvider?
    var systemUtility: SystemUtility?

    var isSelectedTextEditable: Bool = false

    var onStartMonitoringKeyboard: (@MainActor () -> ())?

    /// Cancels any in-flight selection task so stale async reads never proceed into force-copy.
    func cancelActiveSelection(causedByUserCopy: Bool = false) {
        if causedByUserCopy {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    PasteboardSelectionCapture.shared.notifyUserCopyObserved()
                }
            } else {
                Task { @MainActor in
                    PasteboardSelectionCapture.shared.notifyUserCopyObserved()
                }
            }
        }

        let previousTask: Task<(), Never>? = activeState.withLock { state in
            state.generation &+= 1
            let task = state.task
            state.task = nil
            return task
        }
        previousTask?.cancel()
    }

    func getSelectedTextSnapshot(
        isCurrent: @escaping () -> Bool = { true },
        onStartMonitoringKeyboard: (@MainActor () -> ())? = nil,
        completion: @escaping (SelectedTextSnapshot?) -> ()
    ) {
        let frontmostApp = contextProvider?.frontmostApplication
        let frontmostBundleID = frontmostApp?.bundleIdentifier ?? ""
        let urlRequestID = contextProvider?.beginSelectionURLRequest()
        logInfo("getSelectedText in App: \(String(describing: frontmostApp))")

        isSelectedTextEditable = false
        updateEndPoint()

        guard let systemUtility else {
            completion(nil)
            return
        }

        let isFocusedTextField = systemUtility.isFocusedTextField()
        logInfo("Is focused text field: \(isFocusedTextField ? "YES" : "NO")")

        let (generation, previousTask): (UInt64, Task<(), Never>?) = activeState.withLock { state in
            state.generation &+= 1
            let prior = state.task
            state.task = nil
            return (state.generation, prior)
        }
        previousTask?.cancel()

        let task = Task { [weak self] in
            defer {
                self?.clearActiveTaskIfCurrent(generation: generation)
            }
            guard let self else {
                completion(nil)
                return
            }
            let snapshot = await resolveSelectedTextSnapshot(
                systemUtility: systemUtility,
                frontmostBundleID: frontmostBundleID,
                urlRequestID: urlRequestID,
                isCurrent: isCurrent,
                onStartMonitoringKeyboard: onStartMonitoringKeyboard
            )
            completion(Task.isCancelled || !isCurrent() ? nil : snapshot)
        }

        let superseded = activeState.withLock { state -> Bool in
            guard state.generation == generation else { return true }
            state.task = task
            return false
        }
        if superseded {
            task.cancel()
        }
    }

    func getSelectedText(completion: @escaping (String?) -> ()) {
        getSelectedTextSnapshot { snapshot in
            completion(snapshot?.text)
        }
    }

    func getSelectedText() async -> String? {
        await withCheckedContinuation { continuation in
            getSelectedText { text in
                continuation.resume(returning: text)
            }
        }
    }

    // MARK: Private

    private struct ActiveSelectionState {
        var generation: UInt64 = 0
        var task: Task<(), Never>?
    }

    private let activeState = OSAllocatedUnfairLock(initialState: ActiveSelectionState())

    private func clearActiveTaskIfCurrent(generation: UInt64) {
        activeState.withLock { state in
            if state.generation == generation {
                state.task = nil
            }
        }
    }

    private func resolveSelectedTextSnapshot(
        systemUtility: SystemUtility,
        frontmostBundleID: String,
        urlRequestID: UInt64?,
        isCurrent: @escaping () -> Bool,
        onStartMonitoringKeyboard: (@MainActor () -> ())?
    ) async
        -> SelectedTextSnapshot? {
        do {
            let text = try await systemUtility.getSelectedText(strategy: .accessibility)?.trim() ?? ""
            guard isCurrent(), !Task.isCancelled else { return nil }
            let editable = systemUtility.isFocusedTextField()
            isSelectedTextEditable = editable
            let isBrowser = AppleScriptTask.isBrowserSupportingAppleScript(frontmostBundleID)
            let preferAppleScript = AppConfiguration.shared.preferAppleScriptAPI

            if !text.isEmpty {
                if AppConfiguration.shared.autoSelectText {
                    let startMonitoring = onStartMonitoringKeyboard ?? self.onStartMonitoringKeyboard
                    await startMonitoring?()
                }
                guard isCurrent(), !Task.isCancelled else { return nil }
                if !isBrowser || !preferAppleScript {
                    if isBrowser {
                        requestBrowserURL(bundleID: frontmostBundleID, requestID: urlRequestID)
                    }
                    return .init(
                        text: text,
                        selectTextType: .accessibility,
                        isEditable: editable
                    )
                }
            }

            if contextProvider?.useAccessibilityForFirstTime() == true {
                if AXIsProcessTrustedWithOptions([
                    kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
                ] as CFDictionary) == false {
                    return nil
                }
            }

            guard isCurrent(), !Task.isCancelled else { return nil }

            if isBrowser {
                return await getSelectedTextFromBrowser(
                    bundleID: frontmostBundleID,
                    isCurrent: isCurrent,
                    accessibilityFallback: text,
                    urlRequestID: urlRequestID
                )
            }

            if text.isEmpty {
                return await handleForceGetSelectedTextOnAXError(isCurrent: isCurrent, axError: .success)
            }

            return .init(text: text, selectTextType: .accessibility, isEditable: editable)
        } catch let error as NSError {
            guard isCurrent(), !Task.isCancelled else { return nil }
            if AppleScriptTask.isBrowserSupportingAppleScript(frontmostBundleID) {
                requestBrowserURL(bundleID: frontmostBundleID, requestID: urlRequestID)
            }
            let axError = AXError(rawValue: Int32(error.code)) ?? .failure
            return await handleForceGetSelectedTextOnAXError(isCurrent: isCurrent, axError: axError)
        }
    }

    private func requestBrowserURL(bundleID: String, requestID: UInt64?) {
        guard let contextProvider, let requestID else { return }
        Task {
            guard contextProvider.currentSelectionURLRequestID == requestID else { return }
            do {
                let url = try await AppleScriptTask.getCurrentTabURLFromBrowser(bundleID)
                contextProvider.recordSelectionURL(url, requestID: requestID)
            } catch {
                logError("Failed to get browser tab url: \(error)")
            }
        }
    }

    private func updateEndPoint() {
        EventMonitor.shared.endPoint = NSEvent.mouseLocation
    }

    private func getSelectedTextFromBrowser(
        bundleID: String,
        isCurrent: @escaping () -> Bool,
        accessibilityFallback: String,
        urlRequestID: UInt64?
    ) async
        -> SelectedTextSnapshot? {
        // Defer browser tab URL analytics until after selection finishes so it cannot block
        // the 200ms selection script on the shared serial AppleScript queue.
        defer {
            if isCurrent(), !Task.isCancelled {
                requestBrowserURL(bundleID: bundleID, requestID: urlRequestID)
            }
        }
        do {
            let selectedText = try await AppleScriptTask.getSelectedTextFromBrowser(bundleID)
            guard isCurrent(), !Task.isCancelled else { return nil }
            let trimmed = selectedText?.trim() ?? ""
            if !trimmed.isEmpty {
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                isSelectedTextEditable = isEditable
                return .init(text: trimmed, selectTextType: .appleScript, isEditable: isEditable)
            }
            logInfo("AppleScript get selected text is empty, try to use force get selected text for browser")
            return await tryForceGetSelectedText(isCurrent: isCurrent)
        } catch {
            guard isCurrent(), !Task.isCancelled else { return nil }
            logError("Browser selection failed: \((error as NSError).code)")
            if !accessibilityFallback.isEmpty {
                logInfo("Falling back to accessibility selection")
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                isSelectedTextEditable = isEditable
                return .init(
                    text: accessibilityFallback,
                    selectTextType: .accessibility,
                    isEditable: isEditable
                )
            }
            return await tryForceGetSelectedText(isCurrent: isCurrent)
        }
    }

    private func handleForceGetSelectedTextOnAXError(
        isCurrent: @escaping () -> Bool,
        axError: AXError
    ) async
        -> SelectedTextSnapshot? {
        guard isCurrent(), !Task.isCancelled, shouldForceGetSelectedText(axError: axError) else {
            return nil
        }
        return await tryForceGetSelectedText(isCurrent: isCurrent)
    }

    private func tryForceGetSelectedText(isCurrent: @escaping () -> Bool) async -> SelectedTextSnapshot? {
        guard isCurrent(), !Task.isCancelled else { return nil }
        if isFrontmostAppSelf() {
            logInfo("Frontmost app is Easydict, skip force get selected text")
            return nil
        }

        // 显式快捷键查询是用户主动动作，不受强制取词开关限制
        let isZenBrowser = contextProvider?.frontmostApplication?.bundleIdentifier == AppBundleIDs.zenBrowser
        let allowForce = EventMonitor.shared.actionType == .shortcutQuery
            || AppConfiguration.shared.enableForceGetSelectedText
            || isZenBrowser
        logInfo("Allow force get selected text: \(allowForce ? "YES" : "NO")")
        guard allowForce else {
            return nil
        }

        guard let contextProvider, let systemUtility else {
            return nil
        }

        let copy = SelectionCopy(context: contextProvider, utility: systemUtility, isCurrent: isCurrent)
        let snapshot = await copy.read(preference: AppConfiguration.shared.forceGetSelectedTextType)
        guard isCurrent(), !Task.isCancelled else { return nil }
        if let editable = copy.isEditable { isSelectedTextEditable = editable }
        return snapshot
    }

    private func shouldForceGetSelectedText(axError: AXError) -> Bool {
        let enableForce = AppConfiguration.shared.enableForceGetSelectedText
        logInfo("Enable force get selected text: \(enableForce ? "YES" : "NO")")

        let application = contextProvider?.frontmostApplication
        let bundleID = application?.bundleIdentifier ?? ""
        if isFrontmostAppSelf() {
            logInfo("Frontmost app is Easydict, skip force get selected text")
            return false
        }

        // 显式快捷键查询是用户主动动作，不受强制取词开关限制
        if EventMonitor.shared.actionType == .shortcutQuery {
            logInfo("Shortcut query, allow force get selected text regardless of setting")
            return true
        }

        if bundleID == AppBundleIDs.zenBrowser {
            logInfo("Zen Browser Accessibility text unavailable, allow force get selected text")
            return true
        }

        guard enableForce else { return false }

        if axError == .noValue {
            logInfo("error: kAXErrorNoValue, unsupported Accessibility App: \(String(describing: application))")
            logError("This error type allow force get selected text")
            return true
        }

        let allowedAppErrorDict: [AXError: [String]] = [
            .success: [
                "com.microsoft.VSCode",
                "com.jetbrains.intellij.ce",
                "com.foxitsoftware.FoxitReaderLite",
                "com.foxit-software.Foxit.PDF.Reader",
                "com.foxit-software.Foxit.PDF.Editor",
                AppBundleIDs.books,
                // iTerm2 的 AXTextArea 读取偶发返回空文本（macOS 26.x 实测），需走强制取词
                "com.googlecode.iterm2",
            ],
            .attributeUnsupported: [
                AppBundleIDs.sublimeText,
                "com.microsoft.Word",
                "com.microsoft.Powerpoint",
                AppBundleIDs.weChat,
                "com.readdle.PDFExpert-Mac",
                "org.zotero.zotero",
                "com.apple.iWork.Pages",
                "com.apple.iWork.Keynote",
                "com.apple.iWork.Numbers",
                "com.apple.freeform",
                "org.mozilla.firefox",
                "com.openai.chat",
                // Warp's AXTextArea does not expose AXSelectedText (kAXErrorAttributeUnsupported)
                "dev.warp.Warp-Stable",
                "dev.warp.Warp-Preview",
            ],
            .failure: [
                "com.apple.dt.Xcode",
            ],
        ]

        if let bundleIDs = allowedAppErrorDict[axError], bundleIDs.contains(bundleID) {
            logError("Allow force get selected text: \(axError), \(String(describing: application))")
            return true
        }

        logInfo("After check axError: \(axError), not use force get selected text: \(String(describing: application))")
        return false
    }

    private func isFrontmostAppSelf() -> Bool {
        let easydictBundleID = Bundle.main.bundleIdentifier ?? ""
        let frontmostBundleID = contextProvider?.frontmostApplication?.bundleIdentifier ?? ""
        return !easydictBundleID.isEmpty && easydictBundleID == frontmostBundleID
    }
}

// MARK: - SelectedTextSnapshot

/// Captures selected text with metadata for downstream handlers.
struct SelectedTextSnapshot {
    let text: String?
    let selectTextType: SelectionMethod
    let isEditable: Bool
}
