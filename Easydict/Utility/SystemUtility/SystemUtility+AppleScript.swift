//
//  SystemUtility+AppleScript.swift
//  Easydict
//
//  Created by tisfeng on 2025/9/2.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit

/// Frontmost application bundle identifier.
var frontmostAppBundleID: String {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
}

extension SystemUtility {
    /// Select all text using AppleScript in browser.
    func selectAllByAppleScript() async throws {
        logInfo("Select all text using AppleScript")
        try await runBrowserAppleScriptAction("select all text") { bundleID in
            try await AppleScriptTask.selectAllInputTextInBrowser(bundleID)
        }
    }

    /// Insert text using AppleScript in browser.
    func insertTextByAppleScript(_ text: String) async throws {
        try await runBrowserAppleScriptAction("insert text") { bundleID in
            try await AppleScriptTask.insertTextInBrowser(text, bundleID: bundleID)
        }
    }

    private func runBrowserAppleScriptAction(
        _ actionName: String,
        action: (String) async throws -> Bool
    ) async throws {
        let bundleID = frontmostAppBundleID
        guard try await action(bundleID) else {
            let errorMessage = "Failed to \(actionName) using AppleScript in app: \(bundleID)"
            logError(errorMessage)
            throw QueryError(type: .appleScript, message: errorMessage)
        }
    }
}
