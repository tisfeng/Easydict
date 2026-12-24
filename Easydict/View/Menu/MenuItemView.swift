//
//  MenuItemView.swift
//  Easydict
//
//  Created by Kyle on 2023/12/29.
//  Copyright © 2023 izual. All rights reserved.
//

import Defaults
import SettingsAccess
import SFSafeSymbols
import Sparkle
import SwiftUI

// MARK: - MenuItemView

struct MenuItemView: View {
    // MARK: Internal

    var body: some View {
        // .menuBarExtraStyle为 .menu 时某些控件可能会失效，只能显示内容（按照菜单项高度、图像以 template 方式渲染）无法交互
        // 比如 Stepper、Slider 等，像基本的 Button、Text、Divider、Image 等还是能正常显示的。
        // Button 和Label的systemImage是不会渲染的
        Group {
            versionItem

            Divider()

            inputItem.keyboardShortcut(.inputTranslate)
            selectWordItem.keyboardShortcut(.selectTranslate)
            pasteboardTranslateItem.keyboardShortcut(.pasteboardTranslate)

            if mouseSelectTranslateWindowType != shortcutSelectTranslateWindowType {
                miniWindowItem.keyboardShortcut(.showMiniWindow)
            }

            Divider()

            screenshotItem.keyboardShortcut(.snipTranslate)
            silentScreenshotOCRItem.keyboardShortcut(.silentScreenshotOCR)

            if showOCRMenuItems {
                screenshotOCRItem
                pasteboardOCRItem
                showOCRWindowItem
            }

            Divider()

            translateAndReplaceItem.keyboardShortcut(.translateAndReplace)
            polishAndReplaceItem.keyboardShortcut(.polishAndReplace)

            Divider()

            settingItem.keyboardShortcut(.init(","))
            checkUpdateItem
            helpItem

            Divider()

            quitItem.keyboardShortcut(.init("q"))
        }
        .task(id: includeBetaUpdates) {
            latestVersion = await GitHubReleaseFetcher.newerVersion(
                than: currentVersion,
                includePrerelease: includeBetaUpdates
            )
        }
    }

    // MARK: - Menu Items

    @ViewBuilder var inputItem: some View {
        menuItem(for: .inputTranslate)
    }

    // MARK: Private

    @ObservedObject private var store = MenuItemStore()

    @State private var currentVersion =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

    @State private var latestVersion: String?

    @Environment(\.openURL) private var openURL

    @Default(.showOCRMenuItems) private var showOCRMenuItems
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType
    @Default(.includeBetaUpdates) private var includeBetaUpdates

    private var versionString: String {
        let defaultLabel = "Easydict  \(currentVersion)"
        if let latestVersion {
            return defaultLabel + "  (✨\(latestVersion) )"
        } else {
            return defaultLabel
        }
    }

    @ViewBuilder private var screenshotItem: some View {
        menuItem(for: .snipTranslate)
    }

    @ViewBuilder private var selectWordItem: some View {
        menuItem(for: .selectTranslate)
    }

    @ViewBuilder private var pasteboardTranslateItem: some View {
        menuItem(for: .pasteboardTranslate)
    }

    @ViewBuilder private var polishAndReplaceItem: some View {
        menuItem(for: .polishAndReplace)
    }

    @ViewBuilder private var translateAndReplaceItem: some View {
        menuItem(for: .translateAndReplace)
    }

    @ViewBuilder private var miniWindowItem: some View {
        menuItem(for: .showMiniWindow)
    }

    @ViewBuilder private var silentScreenshotOCRItem: some View {
        menuItem(for: .silentScreenshotOCR)
    }

    @ViewBuilder private var screenshotOCRItem: some View {
        menuItem(for: .screenshotOCR)
    }

    @ViewBuilder private var pasteboardOCRItem: some View {
        menuItem(for: .pasteboardOCR)
    }

    @ViewBuilder private var showOCRWindowItem: some View {
        menuItem(for: .showOCRWindow)
    }

    // MARK: - Other Items

    /// Version item
    @ViewBuilder private var versionItem: some View {
        Button(versionString) {
            openURL(AppConstants.releasesURL)
        }
    }

    /// Settings item
    @ViewBuilder private var settingItem: some View {
        let titleKey: LocalizedStringKey = "menubar.settings"
        if #available(macOS 14.0, *) {
            SettingsLink {
                Text(titleKey)
            } preAction: {
                logInfo("Open App Settings")
                NSApplication.shared.activateApp()
            } postAction: {
                // nothing to do
            }
        } else {
            Button(titleKey) {
                logInfo("Open App Settings")
                NSApplication.shared.activateApp()

                // Refer https://stackoverflow.com/a/77265223/8378840
                NSApplication.shared.sendAction(
                    Selector(("showSettingsWindow:")), to: nil, from: nil
                )
            }
        }
    }

    /// Check Updates item
    @ViewBuilder private var checkUpdateItem: some View {
        Button("app.check_updates") {
            logInfo("Check Updates")
            NSApp.activateApp()
            AppConfiguration.shared.updater.checkForUpdates()
        }
        .disabled(!store.canCheckForUpdates)
    }

    /// Quit item
    @ViewBuilder private var quitItem: some View {
        Button("menubar.quit") {
            logInfo("Quit Application")
            NSApplication.shared.terminate(nil)
        }
    }

    /// Help item
    @ViewBuilder private var helpItem: some View {
        Menu("menubar.help") {
            Button("common.feedback") {
                logInfo("Open Feedback")
                openURL(AppConstants.issuesURL)
            }
            Button("menubar.export_log") {
                exportLogAction()
            }
            Button("menubar.log_directory") {
                logInfo("Open Log Directory")
                openLogDirectoryAction()
            }
        }
    }

    private func openLogDirectoryAction() {
        let directoryURL = AppPathManager.current.appLogDirectory
        Task.detached(priority: .userInitiated) {
            CrashReportArchiver.shared.archiveSystemCrashReports()
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            await MainActor.run {
                _ = NSWorkspace.shared.open(directoryURL)
            }
        }
    }

    private func exportLogAction() {
        logInfo("Export Log")
        let settings = DiagnosticSettings()
        let directoryURL = AppPathManager.current.logsDirectory
        Task.detached(priority: .userInitiated) {
            CrashReportArchiver.shared.archiveSystemCrashReports()
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let downloadDirectory = FileManager.default.urls(
                for: .downloadsDirectory, in: .userDomainMask
            )[0]
            let exporter = LogArchiveExporter()
            let exportedURL = exporter.exportDirectory(
                directoryURL,
                to: downloadDirectory,
                appName: "Easydict",
                settings: settings
            )
            await MainActor.run {
                if let exportedURL {
                    NSWorkspace.shared.selectFile(
                        exportedURL.path(percentEncoded: false),
                        inFileViewerRootedAtPath: ""
                    )
                } else {
                    logError("Export log failed")
                }
            }
        }
    }
}

// MARK: - MenuItemView Extensions

extension MenuItemView {
    /// Create a menu item from ShortcutAction configuration
    fileprivate func menuItem(for shortcutType: ShortcutAction) -> some View {
        MenuItemBuilder(
            data: MenuItemData(
                icon: shortcutType.icon,
                title: shortcutType.title,
                action: shortcutType.executeAction
            )
        )
    }
}

// MARK: - MenuItemData

/// Data structure for menu items
private struct MenuItemData {
    // MARK: Lifecycle

    init(icon: SFSymbol, title: LocalizedStringResource, action: @escaping () -> ()) {
        self.icon = icon
        self.title = title
        self.action = action
    }

    // MARK: Internal

    let icon: SFSymbol
    let title: LocalizedStringResource
    let action: () -> ()
}

// MARK: - MenuItemBuilder

/// Builder for creating consistent menu items
private struct MenuItemBuilder: View {
    let data: MenuItemData

    var body: some View {
        Button {
            logInfo("Menu Action: \(data.title.key)")
            data.action()
        } label: {
            HStack {
                Image(systemSymbol: data.icon)
                Text(data.title)
            }
        }
    }
}

// MARK: - MenuItemStore

final class MenuItemStore: ObservableObject {
    // MARK: Lifecycle

    init() {
        AppConfiguration.shared.updater
            .publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }

    // MARK: Internal

    @Published var canCheckForUpdates = false
}

#Preview {
    MenuItemView()
}
