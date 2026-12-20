//
//  AppContextProvider.swift
//  Easydict
//
//  Created by tisfeng on 2025/xx/xx.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation
import os

// MARK: - AppContextProvider

/// Provides application and selection context for event monitoring.
final class AppContextProvider {
    // MARK: Internal

    var frontmostApplication: NSRunningApplication? {
        NSWorkspace.shared.frontmostApplication ?? NSRunningApplication.current
    }

    var browserTabURLString: String? {
        selectionURL.withLock { $0.url }
    }

    var currentSelectionURLRequestID: UInt64 {
        selectionURL.withLock { $0.id }
    }

    func frontmostAppTriggerType(forceGetSelectedTextType: ForceGetSelectedTextType) -> SelectionTrigger {
        let defaultAppModelList = defaultAppTriggerList(forceGetSelectedTextType: forceGetSelectedTextType)
        let userAppModelList = LocalStorage.shared().selectTextTypeAppModelList

        let appBundleID = frontmostApplication?.bundleIdentifier ?? ""
        // Cmd+A follows the same default auto-selection policy as mouse and
        // Shift triggers, while per-app configs can still opt out.
        let defaultType: SelectionTrigger = [.doubleClick, .tripleClick, .dragged, .shift, .selectAllShortcut]

        var type = appSelectTextActionType(
            appBundleID: appBundleID,
            appModelList: defaultAppModelList,
            defaultType: defaultType
        )

        type = appSelectTextActionType(
            appBundleID: appBundleID,
            appModelList: userAppModelList,
            defaultType: type
        )

        return type
    }

    /// Invalidate the previous URL before selection completion can trigger analytics.
    func beginSelectionURLRequest() -> UInt64 {
        selectionURL.withLock { state in
            state.id &+= 1
            state.url = nil
            return state.id
        }
    }

    func recordSelectionURL(_ url: String?, requestID: UInt64) {
        selectionURL.withLock { state in
            guard state.id == requestID else { return }
            state.url = url
        }
    }

    func useAccessibilityForFirstTime() -> Bool {
        let defaults = UserDefaults.standard
        let hasUsedAutoSelectText = defaults.bool(forKey: Constants.hasUsedAutoSelectTextKey)
        if !hasUsedAutoSelectText {
            defaults.set(true, forKey: Constants.hasUsedAutoSelectTextKey)
            return true
        }
        return false
    }

    // MARK: Private

    private enum Constants {
        static let hasUsedAutoSelectTextKey = "kHasUsedAutoSelectTextKey"
        /// Screen mirroring hosts where drags represent remote touch input.
        /// See Easydict issue #1254, comment 5106847698:
        /// https://github.com/tisfeng/Easydict/issues/1254#issuecomment-5106847698
        static let screenMirrorIDs = [
            "com.apple.ScreenContinuity",
            "com.catchingnow.andfiles.fusionhost",
            "com.catchingnow.andfiles.phonescreenhost",
        ]
        /// 前台状态由截图浮层等辅助窗口占据的进程:此时鼠标事件是截图指令而不是划词,
        /// 自动取词会对其执行强制复制,备份/恢复剪贴板的窗口期会破坏刚写入的截图内容。
        static let overlayHelperIDs = [
            "com.electron.lark.helper",
        ]
    }

    private let selectionURL = OSAllocatedUnfairLock(initialState: (id: UInt64(0), url: String?.none))

    private func appSelectTextActionType(
        appBundleID: String,
        appModelList: [AppTriggerConfig],
        defaultType: SelectionTrigger
    )
        -> SelectionTrigger {
        var triggerType = defaultType
        for appModel in appModelList where appModel.appBundleID == appBundleID {
            triggerType = appModel.triggerType
            logInfo("Hit app bundleID: \(appBundleID), triggerType: \(triggerType)")
        }
        return triggerType
    }

    private func defaultAppTriggerList(forceGetSelectedTextType: ForceGetSelectedTextType) -> [AppTriggerConfig] {
        var appTriggerList = (Constants.screenMirrorIDs + Constants.overlayHelperIDs).map {
            AppTriggerConfig(appBundleID: $0, triggerType: [])
        }
        if forceGetSelectedTextType == .simulatedShortcutCopy {
            let wechat = AppTriggerConfig()
            wechat.appBundleID = AppBundleIDs.weChat
            wechat.triggerType = [.doubleClick, .tripleClick]
            appTriggerList.append(wechat)

            if let mainBundleID = Bundle.main.bundleIdentifier, !mainBundleID.isEmpty {
                let currentApp = AppTriggerConfig(appBundleID: mainBundleID, triggerType: [])
                appTriggerList.append(currentApp)
            }
        }
        return appTriggerList
    }
}
