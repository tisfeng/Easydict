//
//  GeneralTab.swift
//  Easydict
//
//  Created by Kyle on 2023/12/29.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import Defaults
import LaunchAtLogin
import SFSafeSymbols
import SwiftUI

// MARK: - GeneralTab

struct GeneralTab: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Picker("setting.general.language", selection: $appLanguage) {
                    ForEach(AppLanguage.allCases, id: \.rawValue) { language in
                        Text(language.name)
                            .tag(language)
                    }
                }
                .onChange(of: appLanguage) { _ in
                    NotificationCenter.default.post(name: .languagePreferenceChanged, object: nil)
                }

                Picker(
                    "setting.general.appearance.light_dark_appearance",
                    selection: $appearanceType
                ) {
                    ForEach(AppearanceType.allCases, id: \.rawValue) { option in
                        Text(option.localizedStringResource)
                            .tag(option)
                    }
                }

                fontSizeSlider

                LaunchAtLogin.Toggle {
                    Text("launch_at_startup")
                }
                .onChange(of: LaunchAtLogin.isEnabled) { newValue in
                    logSettings(["launch_at_startup": newValue])
                }
            } header: {
                Text("setting.general.app_setting.header")
            }

            Section {
                Toggle(isOn: $enableQueryRecords) {
                    SettingRowLabel(
                        titleKey: "setting.general.query_records",
                        subtitleKey: "setting.general.query_records.description"
                    )
                }

                if enableQueryRecords {
                    SheetChevronRow(
                        "setting.general.query_records.view",
                        sheetTitle: "setting.general.query_records",
                        width: 680,
                        height: 540
                    ) {
                        QueryRecordsSheet()
                    }
                }
            }

            Section {
                SheetChevronRow("setting.general.menu_bar") {
                    MenuBarSettingsSheet()
                }

                SheetChevronRow("privacy", width: 560, height: 340) {
                    PrivacySettingsSheet()
                }

                SheetChevronRow("setting.general.integrations") {
                    IntegrationsSettingsSheet()
                }

                SheetChevronRow {
                    SheetChevronTextLabel(
                        titleKey: "setting.advance.header.anki_connect",
                        trailingKey: enableAnkiConnect ? "setting.sheet.enabled" : "setting.sheet.disabled"
                    )
                } content: {
                    AnkiConnectSettingsView()
                }

                SheetChevronRow(
                    "check_updates",
                    trailingText: "v\(version)",
                    width: 560
                ) {
                    UpdatesSheet(version: version)
                }
            } header: {
                Text("setting.general.other.header")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @AppStorage(AppLanguage.preferenceKey) private var appLanguage = AppLanguage.current

    @Default(.appearanceType) private var appearanceType
    @Default(.fontSizeOptionIndex) private var fontSizeOptionIndex
    @Default(.enableQueryRecords) private var enableQueryRecords
    @Default(.enableAnkiConnect) private var enableAnkiConnect

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private var fontSizeSlider: some View {
        let bindingFontSize = Binding<Double>(
            get: { Double(fontSizeOptionIndex) },
            set: { newValue in fontSizeOptionIndex = UInt(newValue) }
        )

        return VStack(alignment: .leading, spacing: 6) {
            Slider(value: bindingFontSize, in: 0.0 ... 4.0, step: 1) {
                Text("setting.general.font.font_size.label")
            } minimumValueLabel: {
                Text("small")
                    .font(.system(size: 10))
            } maximumValueLabel: {
                Text("large")
                    .font(.system(size: 14))
            }

            Text("hints_keyboard_shortcuts_font_size")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func logSettings(_ parameters: [String: Any]) {
        AnalyticsService.logEvent(withName: "settings", parameters: parameters)
    }
}

// MARK: - MenuBarSettingsSheet

private struct MenuBarSettingsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: $hideMenuBarIcon.didSet(execute: { state in
                        if state {
                            if !shortcutsHaveSetuped {
                                Defaults[.hideMenuBarIcon] = false
                                showRefuseAlert = true
                            } else {
                                showHideMenuBarIconAlert = true
                            }
                        }
                    })
                ) {
                    Text("hide_menu_bar_icon")
                }

                Picker("modify_menubar_icon", selection: $selectedMenuBarIcon) {
                    ForEach(MenuBarIconType.allCases) { option in
                        Label {
                            EmptyView()
                        } icon: {
                            Image(option.rawValue)
                                .renderingMode(.template)
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert(I18nHelper.localizedString("hide_menu_bar_icon"), isPresented: $showRefuseAlert) {
            Button(I18nHelper.localizedString("ok")) {
                showRefuseAlert = false
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("refuse_hide_menu_bar_icon_msg"))
        }
        .alert(I18nHelper.localizedString("hide_menu_bar_icon"), isPresented: $showHideMenuBarIconAlert) {
            HStack {
                Button(I18nHelper.localizedString("ok")) {
                    showHideMenuBarIconAlert = false
                }
                Button(I18nHelper.localizedString("cancel")) {
                    Defaults[.hideMenuBarIcon] = false
                }
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("hide_menu_bar_icon_msg"))
        }
    }

    // MARK: Private

    @State private var showRefuseAlert = false
    @State private var showHideMenuBarIconAlert = false

    @Default(.hideMenuBarIcon) private var hideMenuBarIcon
    @Default(.selectedMenuBarIcon) private var selectedMenuBarIcon

    private var shortcutsHaveSetuped: Bool {
        Defaults[.inputShortcut] != nil || Defaults[.selectionShortcut] != nil
    }
}

// MARK: - IntegrationsSettingsSheet

private struct IntegrationsSettingsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle("setting.advance.enable_http_server", isOn: $enableHTTPServer)

                LabeledContent {
                    TextField(text: $httpPort, prompt: Text(verbatim: "8080")) {
                        EmptyView()
                    }
                    .frame(width: 100)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: httpPort) { newValue in
                        httpPort = newValue.filter { $0.isNumber }
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.advance.http_port",
                        subtitleKey: "setting.advance.http_port_desc"
                    )
                }
            } header: {
                Text("setting.advance.header.http_server")
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(cliStatusDescription)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        switch cliStatus {
                        case .installed:
                            Button("setting.cli.uninstall") {
                                uninstallCLI()
                            }
                        case .notInstalled:
                            Button("setting.cli.install") {
                                installCLI()
                            }
                        case .installedElsewhere:
                            Button("setting.cli.reinstall") {
                                installCLI()
                            }
                        case .binaryMissing, .conflictWithFile:
                            EmptyView()
                        }
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.cli.install_title",
                        subtitleKey: "setting.cli.install_desc"
                    )
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Text(CLIInstaller.defaultLinkPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Button(copiedCLICommand ? "setting.cli.copied" : "setting.cli.copy_command") {
                            copyCLICommand()
                        }
                    }
                } label: {
                    SettingRowLabel(titleKey: "setting.cli.path_title")
                }
            } header: {
                Text("setting.cli.header")
            }

            Section {
                Toggle(isOn: $enableVocabularyNotebook) {
                    SettingRowLabel(
                        titleKey: "setting.advance.vocabulary_notebook",
                        subtitleKey: "setting.advance.vocabulary_notebook_desc"
                    )
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Text(displayedVocabularyNotebookDirectory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Button("setting.advance.vocabulary_notebook_choose_directory") {
                            chooseVocabularyNotebookDirectory()
                        }
                    }
                } label: {
                    SettingRowLabel(titleKey: "setting.advance.vocabulary_notebook_directory")
                }
                .disabled(!enableVocabularyNotebook)
            } header: {
                Text("setting.advance.header.vocabulary_notebook")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshCLIStatus()
        }
    }

    // MARK: Private

    @State private var cliStatus: CLIInstallStatus = CLIInstaller.currentStatus()
    @State private var copiedCLICommand = false

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort
    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    private var cliStatusDescription: String {
        switch cliStatus {
        case .installed:
            String(localized: "setting.cli.status.installed")
        case .notInstalled:
            String(localized: "setting.cli.status.not_installed")
        case .installedElsewhere:
            String(localized: "setting.cli.status.other_version")
        case .conflictWithFile:
            String(localized: "setting.cli.status.conflict")
        case .binaryMissing:
            String(localized: "setting.cli.status.unavailable")
        }
    }

    /// The directory path shown in the picker row, or a placeholder when unset.
    private var displayedVocabularyNotebookDirectory: String {
        vocabularyNotebookDirectory.isEmpty
            ? I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_placeholder")
            : vocabularyNotebookDirectory
    }

    private func refreshCLIStatus() {
        cliStatus = CLIInstaller.currentStatus()
    }

    private func installCLI() {
        do {
            try CLIInstaller.install()
            refreshCLIStatus()
        } catch {
            showCLIErrorAlert(error)
        }
    }

    private func uninstallCLI() {
        do {
            try CLIInstaller.uninstall()
            refreshCLIStatus()
        } catch {
            showCLIErrorAlert(error)
        }
    }

    private func copyCLICommand() {
        CLIInstaller.manualInstallCommand.copyToPasteboard()
        copiedCLICommand = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copiedCLICommand = false
        }
    }

    private func showCLIErrorAlert(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "setting.cli.header")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "ok"))
        alert.runModal()
    }

    /// Presents an `NSOpenPanel` for choosing the vocabulary notebook directory.
    private func chooseVocabularyNotebookDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = I18nHelper.localizedString("setting.advance.vocabulary_notebook_choose_directory")

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        let directory = url.path
        guard FileManager.default.isWritableFile(atPath: directory) else {
            let alert = NSAlert()
            alert.messageText = I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_not_writable")
            alert.addButton(withTitle: I18nHelper.localizedString("ok"))
            alert.runModal()
            return
        }

        vocabularyNotebookDirectory = directory
    }
}

// MARK: - UpdatesSheet

private struct UpdatesSheet: View {
    // MARK: Internal

    let version: String

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("check_for_updates")
                        Text("lastest_version \(displayedLatestVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("check_now") {
                        MyConfiguration.shared.updater.checkForUpdates()
                    }
                }

                Toggle(isOn: $checkUpdaterViewModel.autoChecksForUpdates) {
                    Text("auto_check_update ")
                }

                Toggle(
                    isOn: $includeBetaUpdates.didSet(execute: { state in
                        AnalyticsService.logEvent(
                            withName: "settings",
                            parameters: ["include_beta_updates": state]
                        )
                        if state {
                            MyConfiguration.shared.updater.checkForUpdates()
                        }
                    })
                ) {
                    SettingRowLabel(
                        titleKey: "setting.general.startup_and_update.include_beta",
                        subtitleKey: "setting.general.startup_and_update.include_beta.description"
                    )
                }
            }
        }
        .formStyle(.grouped)
        .task(id: includeBetaUpdates) {
            latestVersion = await GitHubReleaseFetcher.latestVersion(includePrerelease: includeBetaUpdates)
        }
    }

    // MARK: Private

    @StateObject private var checkUpdaterViewModel = CheckUpdaterViewModel()
    @State private var latestVersion: String?

    @Default(.includeBetaUpdates) private var includeBetaUpdates

    /// Never lower than the running version.
    private var displayedLatestVersion: String {
        guard let latestVersion, GitHubReleaseFetcher.isNewer(latestVersion, than: version) else {
            return version
        }
        return latestVersion
    }
}

// MARK: - CheckUpdaterViewModel

private final class CheckUpdaterViewModel: ObservableObject {
    // MARK: Lifecycle

    init() {
        updater
            .publisher(for: \.automaticallyChecksForUpdates)
            .assign(to: &$autoChecksForUpdates)
    }

    // MARK: Internal

    @Published var autoChecksForUpdates = true {
        didSet {
            updater.automaticallyChecksForUpdates = autoChecksForUpdates
        }
    }

    // MARK: Private

    private let updater = MyConfiguration.shared.updater
}

#Preview {
    GeneralTab()
}
