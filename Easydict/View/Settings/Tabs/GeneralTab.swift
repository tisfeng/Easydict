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
                .onChange(of: appLanguage) {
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
                .onChange(of: LaunchAtLogin.isEnabled) { _, newValue in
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
                        width: .wide,
                        height: 540
                    ) {
                        QueryRecordsSheet()
                    }
                }
            }

            Section {
                Toggle("setting.general.word_suggestion.enable", isOn: $enableWordSuggestion)
                Picker("setting.general.word_suggestion.source", selection: $wordSuggestionSource) {
                    Text("setting.general.word_suggestion.source.youdao").tag(WordSuggestionSource.youdao)
                    Text("setting.general.word_suggestion.source.local").tag(WordSuggestionSource.local)
                }
                .disabled(!enableWordSuggestion)
            } header: {
                Text("setting.general.word_suggestion.header")
            } footer: {
                Text("setting.general.word_suggestion.footer")
                    .font(.footnote)
            }

            Section {
                SheetChevronRow("setting.general.menu_bar") {
                    MenuBarSettingsSheet()
                }

                SheetChevronRow("setting.general.privacy", width: .compact, height: 340) {
                    PrivacySettingsSheet()
                }

                SheetChevronRow("setting.general.integrations", width: .wide) {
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
                    width: .compact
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
    @Default(.enableWordSuggestion) private var enableWordSuggestion
    @Default(.wordSuggestionSource) private var wordSuggestionSource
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

#Preview {
    GeneralTab()
}
