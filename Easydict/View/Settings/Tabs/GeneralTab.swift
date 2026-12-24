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
                    Text("setting.general.startup_and_update.launch_at_startup")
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

                SheetChevronRow("setting.general.privacy", width: 560, height: 340) {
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
                    AnkiSettings()
                }

                SheetChevronRow(
                    "app.check_updates",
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
                Text("setting.general.font.small")
                    .font(.system(size: 10))
            } maximumValueLabel: {
                Text("setting.general.font.large")
                    .font(.system(size: 14))
            }

            Text("setting.general.font.shortcut_hint")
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
                    Text("setting.general.menu_bar.hide_icon")
                }

                Picker("setting.general.menu_bar.change_icon", selection: $selectedMenuBarIcon) {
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
        .alert(I18nHelper.localizedString("setting.general.menu_bar.hide_icon"), isPresented: $showRefuseAlert) {
            Button(I18nHelper.localizedString("common.ok")) {
                showRefuseAlert = false
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("setting.general.menu_bar.hide_icon.refused"))
        }
        .alert(
            I18nHelper.localizedString("setting.general.menu_bar.hide_icon"),
            isPresented: $showHideMenuBarIconAlert
        ) {
            HStack {
                Button(I18nHelper.localizedString("common.ok")) {
                    showHideMenuBarIconAlert = false
                }
                Button(I18nHelper.localizedString("common.cancel")) {
                    Defaults[.hideMenuBarIcon] = false
                }
            }
        } message: {
            Text(verbatim: I18nHelper.localizedString("setting.general.menu_bar.hide_icon.message"))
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
                        subtitleKey: "setting.advance.http_port.description"
                    )
                }
            } header: {
                Text("setting.advance.header.http_server")
            }

            Section {
                Toggle(isOn: $enableVocabularyNotebook) {
                    SettingRowLabel(
                        titleKey: "setting.advance.vocabulary_notebook",
                        subtitleKey: "setting.advance.vocabulary_notebook.description"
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
    }

    // MARK: Private

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort
    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    /// The directory path shown in the picker row, or a placeholder when unset.
    private var displayedVocabularyNotebookDirectory: String {
        vocabularyNotebookDirectory.isEmpty
            ? I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_placeholder")
            : vocabularyNotebookDirectory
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
            alert.addButton(withTitle: I18nHelper.localizedString("common.ok"))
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
                        Text("setting.general.startup_and_update.check_for_updates")
                        Text("setting.general.startup_and_update.latest_version \(displayedLatestVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("setting.general.startup_and_update.check_now") {
                        AppConfiguration.shared.updater.checkForUpdates()
                    }
                }

                Toggle(isOn: $checkUpdaterViewModel.autoChecksForUpdates) {
                    Text("setting.general.startup_and_update.auto_check")
                }

                Toggle(
                    isOn: $includeBetaUpdates.didSet(execute: { state in
                        AnalyticsService.logEvent(
                            withName: "settings",
                            parameters: ["include_beta_updates": state]
                        )
                        if state {
                            AppConfiguration.shared.updater.checkForUpdates()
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

    private let updater = AppConfiguration.shared.updater
}

#Preview {
    GeneralTab()
}
