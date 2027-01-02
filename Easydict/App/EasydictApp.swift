//
//  EasydictApp.swift
//  Easydict
//
//  Created by Kyle on 2023/12/28.
//  Copyright © 2023 izual. All rights reserved.
//

import Combine
import Darwin
import Defaults
import Sparkle
import SwiftUI

// MARK: - EasydictEntry

@main
enum EasydictEntry {
    @MainActor
    static func main() {
        LocalizedBundle.install()
        AppPathMigration.prepareForLaunch()
        LaunchArguments.handleLaunch()

        // Ignore SIGPIPE before starting crash services so broken pipes/sockets return EPIPE
        // instead of terminating the process, and Sentry preserves SIG_IGN.
        signal(SIGPIPE, SIG_IGN)
        AnalyticsService.setupCrashService()
        AnalyticsService.logAppInfo()

        // Workaround for macOS 26 Tahoe WindowServer high GPU load: NSWindow subclasses
        // that directly override `_cornerMask` defeat AppKit's mask cache and force the
        // compositor to re-render every frame. Must run before any window is created.
        // See https://github.com/electron/electron/issues/48311
        if #available(macOS 26, *) {
            WindowServerPatch.restoreCornerMask()
        }

        // Workaround for macOS 26 Tahoe: AppKit's AutoFill heuristics launch
        // a per-app "AutoFill" helper process (SafariPlatformSupport.Helper)
        // on text input. Easydict needs no system AutoFill suggestions, so
        // disable the heuristics to keep that helper from spawning.
        if #available(macOS 26, *) {
            UserDefaults.standard.register(
                defaults: ["NSAutoFillHeuristicsEnabled": false]
            )
        }

        // app launch
        EasydictApp.main()
    }
}

// MARK: - EasydictApp

struct EasydictApp: App {
    // MARK: Lifecycle

    init() {
        TTSServiceType.migratePreferencesIfNeeded()
        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded()
        _ = Self.applicationLifecycleSubscriptions
    }

    // MARK: Internal

    var body: some Scene {
        MenuBarExtra(isInserted: $hideMenuBar.toggledValue) {
            MenuItemView()
                .appLanguage()
        } label: {
            Label {
                Text("app.name")
                    .onReceive(
                        NotificationCenter.default.publisher(
                            for: Notification.Name.openSettings,
                            object: nil
                        )
                    ) { _ in
                        openSettings()
                    }
                    .onReceive(
                        NotificationCenter.default.publisher(
                            for: Notification.Name.openPluginPackage,
                            object: nil
                        )
                        .receive(on: DispatchQueue.main)
                    ) { _ in
                        Defaults[.settingsSelectedTab] = SettingsTab.service.rawValue
                        openSettings()
                    }
            } icon: {
                Image(menuBarIcon.rawValue)
                    .resizable()
                    .renderingMode(BuildConfig.isDebug ? .original : .template)
                    .scaledToFit()
            }
            .help("menubar.tooltip")
        }
        .menuBarExtraStyle(.menu)
        .commands {
            EasydictMainMenu() // main menu
        }

        Settings {
            SettingsView()
                .appLanguage()
        }
    }

    // MARK: Private

    private static let configurationObserver = ConfigurationObserver()
    @MainActor private static let httpCLIObservation = CLIService.observeHTTPServices()

    /// Register once per process, independently of view visibility or App reconstruction.
    /// AppKit posts these notifications on the main thread; keep termination delivery synchronous.
    private static let applicationLifecycleSubscriptions: [AnyCancellable] = [
        NotificationCenter.default.publisher(for: NSApplication.didFinishLaunchingNotification)
            .first()
            .sink { _ in
                MainActor.assumeIsolated {
                    performPostLaunchTasks()
                }
            },
        NotificationCenter.default.publisher(for: .serviceHasUpdated)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated { CLIService.updateRuntimes() }
            },
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .first()
            .sink { _ in
                MainActor.assumeIsolated {
                    performTerminationTasks()
                }
            },
    ]

    @Environment(\.openSettings) private var openSettings

    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    // Use `@Default` will cause a purple warning and continuously call `set` of it.
    // I'm not sure why. Just leave `AppStorage` here.
    @AppStorage(Defaults.Key<Bool>.hideMenuBarIcon.name)
    private var hideMenuBar = Defaults.Key<Bool>.hideMenuBarIcon.defaultValue

    @Default(.selectedMenuBarIcon) private var menuBarIcon

    @MainActor
    private static func performPostLaunchTasks() {
        _ = AppUpdater.shared
        PluginManager.shared.loadInstalledPlugins()
        PluginHostUIBridge.shared.start()
        StreamSubscriptions.shared.reload()
        _ = httpCLIObservation // Initial emission also configures window services.
        _ = configurationObserver
        ClaudeCodeService.catalogStore.startAutomaticRefresh()
        GitHubCopilotService.catalogStore.startAutomaticRefresh()
        CodexService.catalogStore.startAutomaticRefresh()
        AntigravityCLIService.catalogStore.startAutomaticRefresh()
        CLIServer.shared.start()
        Task.detached(priority: .utility) {
            CrashReportArchiver.shared.archiveSystemCrashReports()
            try? await Task.sleep(for: .seconds(20))
            CrashReportArchiver.shared.archiveSystemCrashReports()
        }
    }

    /// Persist queued writes synchronously; an asynchronous task may not run before exit.
    @MainActor
    private static func performTerminationTasks() {
        ClaudeCodeService.catalogStore.stopAutomaticRefresh()
        GitHubCopilotService.catalogStore.stopAutomaticRefresh()
        CodexService.catalogStore.stopAutomaticRefresh()
        AntigravityCLIService.catalogStore.stopAutomaticRefresh()
        ClaudeCodeRunner.shutdownSync()
        CodexAppServer.shared.shutdownSync()
        GitHubCopilotACPClient.shared.shutdownSync()
        AntigravityCLI.shutdownSync()
        CLIServer.shared.stop()
        VocabularyNotebookService.shared.flush()
    }
}

extension Bool {
    var toggledValue: Bool {
        get { !self }
        mutating set { self = newValue.toggledValue }
    }
}

// MARK: - MenuBarIconType

enum MenuBarIconType: String, CaseIterable, Defaults.Serializable, Identifiable {
    case square = "square_menu_bar_icon"
    case rounded = "rounded_menu_bar_icon"

    // MARK: Internal

    var id: Self { self }
}
