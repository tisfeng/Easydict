//
//  DiagnosticSettings.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults

// MARK: - DiagnosticSettings

/// Capture effective preferences at export time. Only include bounded values safe for a public report.
struct DiagnosticSettings: Encodable {
    let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let systemVersion = ProcessInfo.processInfo.operatingSystemVersionString
    let accessibilityGranted = AXIsProcessTrusted()
    let hideMenuBarIcon = Defaults[.hideMenuBarIcon]
    let hideMainWindow = Defaults[.hideMainWindow]
    let inputShortcutConfigured = Defaults[.inputShortcut] != nil
    let selectionShortcutConfigured = Defaults[.selectionShortcut] != nil
    let screenshotOCRShortcutConfigured = Defaults[.screenshotOCRShortcut] != nil
    let autoShowQueryIcon = Defaults[.autoShowQueryIcon]
    let autoQuerySelectedText = Defaults[.autoQuerySelectedText]
    let clickQuery = Defaults[.clickQuery]
    let minimumTextLength = Defaults[.autoShowQueryIconMinTextLength]
    let selectionWindow = Defaults[.mouseSelectTranslateWindowType].rawValue
    let pinWindowWhenDisplayed = Defaults[.pinWindowWhenDisplayed]
    let sourceLanguage = Language.allCases.first { $0 == Defaults[.queryFromLanguage] }?.rawValue
    let targetLanguage = Language.allCases.first { $0 == Defaults[.queryToLanguage] }?.rawValue
    let autoCopyTranslation = Defaults[.autoCopyFirstTranslatedText]
    let historyEnabled = Defaults[.enableQueryRecords]
    let showOCRMenuItems = Defaults[.showOCRMenuItems]
    let autoQueryOCRText = Defaults[.autoQueryOCRText]
    let autoCopyOCRText = Defaults[.autoCopyOCRText]
    // Custom identifiers may include user-provided names.
    let usesAppleOCR = Defaults[.ocrServiceID] == ServiceType.apple.rawValue
}
