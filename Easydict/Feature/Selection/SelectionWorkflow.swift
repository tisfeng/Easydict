//
//  SelectionWorkflow.swift
//  Easydict
//
//  Created by tisfeng on 2026/01/08.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - SelectionWorkflow

/// Orchestrates strategies for obtaining selected text.
final class SelectionWorkflow {
    // MARK: Internal

    var contextProvider: AppContextProvider?
    var systemUtility: SystemUtility?

    var isSelectedTextEditable: Bool = false

    var onStartMonitoringKeyboard: (@MainActor () -> ())?

    func getSelectedTextSnapshot(
        isAutomatic: Bool = false,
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

        Task {
            // Word can paste the last copied selection even after the system pasteboard is restored.
            if isAutomatic, frontmostBundleID == AppBundleIDs.microsoftWord, !isFocusedTextField {
                guard isCurrent() else { return completion(nil) }
                let script = """
                with timeout of 10 seconds
                    tell application id "\(AppBundleIDs.microsoftWord)" to return content of selection
                end timeout
                """
                do {
                    let text = try await AppleScriptTask.runAppleScript(
                        script,
                        timeout: 0.2,
                        cacheCompiled: true
                    )?.trim() ?? ""
                    guard isCurrent(), !text.isEmpty else { return completion(nil) }
                    await onStartMonitoringKeyboard?()
                    completion(.init(text: text, selectTextType: .appleScript, isEditable: false))
                } catch {
                    guard isCurrent() else { return completion(nil) }
                    logError("Word selection failed: \((error as? QueryError)?.message ?? error.localizedDescription)")
                    completion(nil)
                }
                return
            }

            do {
                let text = try await systemUtility.getSelectedText(strategy: .accessibility)?.trim() ?? ""
                guard isCurrent() else { return completion(nil) }
                let editable = systemUtility.isFocusedTextField()
                isSelectedTextEditable = editable
                let isBrowser = AppleScriptTask.isBrowserSupportingAppleScript(frontmostBundleID)
                let preferAppleScript = AppConfiguration.shared.preferAppleScriptAPI

                if !text.isEmpty {
                    if AppConfiguration.shared.autoSelectText {
                        let startMonitoring = onStartMonitoringKeyboard ?? self.onStartMonitoringKeyboard
                        await startMonitoring?()
                    }
                    if !isBrowser || !preferAppleScript {
                        if isBrowser {
                            requestBrowserURL(bundleID: frontmostBundleID, requestID: urlRequestID)
                        }
                        completion(
                            .init(
                                text: text,
                                selectTextType: .accessibility,
                                isEditable: editable
                            )
                        )
                        return
                    }
                }

                if contextProvider?.useAccessibilityForFirstTime() == true {
                    if AXIsProcessTrustedWithOptions([
                        kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
                    ] as CFDictionary) == false {
                        completion(nil)
                        return
                    }
                }

                if isBrowser {
                    await getSelectedTextFromBrowser(
                        bundleID: frontmostBundleID,
                        isCurrent: isCurrent,
                        accessibilityFallback: text,
                        urlRequestID: urlRequestID,
                        completion: completion
                    )
                    return
                }

                if text.isEmpty {
                    handleForceGetSelectedTextOnAXError(isCurrent: isCurrent, axError: .success, completion: completion)
                    return
                }

                completion(.init(text: text, selectTextType: .accessibility, isEditable: editable))
            } catch let error as NSError {
                guard isCurrent() else { return completion(nil) }
                if AppleScriptTask.isBrowserSupportingAppleScript(frontmostBundleID) {
                    requestBrowserURL(bundleID: frontmostBundleID, requestID: urlRequestID)
                }
                let axError = AXError(rawValue: Int32(error.code)) ?? .failure
                handleForceGetSelectedTextOnAXError(isCurrent: isCurrent, axError: axError, completion: completion)
            }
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
        urlRequestID: UInt64?,
        completion: @escaping (SelectedTextSnapshot?) -> ()
    ) async {
        // Defer browser tab URL analytics until after selection finishes so it cannot block
        // the 200ms selection script on the shared serial AppleScript queue.
        defer {
            requestBrowserURL(bundleID: bundleID, requestID: urlRequestID)
        }
        do {
            let selectedText = try await AppleScriptTask.getSelectedTextFromBrowser(bundleID)
            guard isCurrent() else { return completion(nil) }
            let trimmed = selectedText?.trim() ?? ""
            if !trimmed.isEmpty {
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                isSelectedTextEditable = isEditable
                completion(.init(text: trimmed, selectTextType: .appleScript, isEditable: isEditable))
                return
            }
            logInfo("AppleScript get selected text is empty, try to use force get selected text for browser")
            tryForceGetSelectedText(isCurrent: isCurrent, completion)
        } catch {
            guard isCurrent() else { return completion(nil) }
            logError("Browser selection failed: \((error as NSError).code)")
            if !accessibilityFallback.isEmpty {
                logInfo("Falling back to accessibility selection")
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                isSelectedTextEditable = isEditable
                completion(.init(
                    text: accessibilityFallback,
                    selectTextType: .accessibility,
                    isEditable: isEditable
                ))
                return
            }
            tryForceGetSelectedText(isCurrent: isCurrent, completion)
        }
    }

    private func handleForceGetSelectedTextOnAXError(
        isCurrent: @escaping () -> Bool,
        axError: AXError,
        completion: @escaping (SelectedTextSnapshot?) -> ()
    ) {
        if shouldForceGetSelectedText(axError: axError) {
            tryForceGetSelectedText(isCurrent: isCurrent, completion)
        } else {
            completion(nil)
        }
    }

    private func tryForceGetSelectedText(
        isCurrent: @escaping () -> Bool,
        _ completion: @escaping (SelectedTextSnapshot?) -> ()
    ) {
        guard isCurrent() else { return completion(nil) }
        if isFrontmostAppSelf() {
            logInfo("Frontmost app is Easydict, skip force get selected text")
            completion(nil)
            return
        }

        // 显式快捷键查询是用户主动动作，不受强制取词开关限制
        let isZenBrowser = contextProvider?.frontmostApplication?.bundleIdentifier == AppBundleIDs.zenBrowser
        let allowForce = EventMonitor.shared.actionType == .shortcutQuery
            || AppConfiguration.shared.enableForceGetSelectedText
            || isZenBrowser
        logInfo("Allow force get selected text: \(allowForce ? "YES" : "NO")")
        guard allowForce else {
            completion(nil)
            return
        }

        guard let contextProvider, let systemUtility else {
            completion(nil)
            return
        }

        let copy = SelectionCopy(context: contextProvider, utility: systemUtility, isCurrent: isCurrent)
        copy.read(preference: AppConfiguration.shared.forceGetSelectedTextType) { [weak self] snapshot in
            guard isCurrent() else { return completion(nil) }
            if let editable = copy.isEditable { self?.isSelectedTextEditable = editable }
            completion(snapshot)
        }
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
                AppBundleIDs.microsoftWord,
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
