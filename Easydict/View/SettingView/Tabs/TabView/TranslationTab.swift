//
//  TranslationTab.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SwiftUI

// MARK: - TranslationTab

/// Primary settings tab for translation languages, automatic query behavior, and shortcuts.
struct TranslationTab: View {
    var body: some View {
        Form {
            Section {
                FirstAndSecondLanguageSettingView()
            } header: {
                Text("setting.general.query_language.header")
            }

            Section {
                ShortcutRows(actions: [.inputTranslate, .selectTranslate, .pasteboardTranslate])

                SheetChevronRow(
                    "setting.shortcuts.all",
                    width: 580,
                    height: 580
                ) {
                    TranslationShortcutsSheet()
                }
            } header: {
                Text("shortcut")
            }

            Section {
                SheetChevronRow(
                    "setting.translation.sheet.window_and_display",
                    width: 580
                ) {
                    WindowDisplaySheet()
                }

                SheetChevronRow(
                    "setting.translation.sheet.language_and_speech",
                    width: 580
                ) {
                    LanguageAndSpeechSheet()
                }

                SheetChevronRow(
                    "setting.translation.sheet.behavior_and_processing",
                    width: 580
                ) {
                    TranslationBehaviorSheet()
                }
            } header: {
                Text("advanced")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - FirstAndSecondLanguageSettingView

private struct FirstAndSecondLanguageSettingView: View {
    // MARK: Internal

    var body: some View {
        Group {
            Picker("setting.general.language.first_language", selection: $firstLanguage) {
                ForEach(TranslationLanguage.allAvailableOptions, id: \.rawValue) { option in
                    Text(verbatim: "\(option.flagEmoji) \(option.localizedName(in: locale))")
                        .tag(option)
                }
            }
            Picker("setting.general.language.second_language", selection: $secondLanguage) {
                ForEach(TranslationLanguage.allAvailableOptions, id: \.rawValue) { option in
                    Text(verbatim: "\(option.flagEmoji) \(option.localizedName(in: locale))")
                        .tag(option)
                }
            }
        }
        .onChange(of: firstLanguage) { [firstLanguage] newValue in
            let oldValue = firstLanguage
            if newValue == secondLanguage {
                secondLanguage = oldValue
                languageDuplicatedAlert = .init(
                    duplicatedLanguage: newValue, setField: .second, setLanguage: oldValue
                )
            }
        }
        .onChange(of: secondLanguage) { [secondLanguage] newValue in
            let oldValue = secondLanguage
            if newValue == firstLanguage {
                firstLanguage = oldValue
                languageDuplicatedAlert = .init(
                    duplicatedLanguage: newValue, setField: .first, setLanguage: oldValue
                )
            }
        }
        .alert(
            I18nHelper.localizedString("setting.general.language.duplicated_alert.title"),
            isPresented: showLanguageDuplicatedAlert,
            presenting: languageDuplicatedAlert
        ) { _ in
            Button(I18nHelper.localizedString("ok")) {}
        } message: { alert in
            Text(alert.message(in: locale))
        }
    }

    // MARK: Private

    private struct LanguageDuplicateAlert {
        enum Field: CustomLocalizedStringResourceConvertible {
            case first
            case second

            // MARK: Internal

            var localizedStringResource: LocalizedStringResource {
                switch self {
                case .first:
                    "setting.general.language.duplicated_alert.field.first"
                case .second:
                    "setting.general.language.duplicated_alert.field.second"
                }
            }
        }

        let duplicatedLanguage: TranslationLanguage
        let setField: Field
        let setLanguage: TranslationLanguage

        func message(in locale: Locale) -> String {
            let duplicate = duplicatedLanguage.localizedName(in: locale)
            let replacement = setLanguage.localizedName(in: locale)
            let fieldName = I18nHelper.localizedString(setField.localizedStringResource)
            return I18nHelper.localizedString(
                "setting.general.language.duplicated_alert \(duplicate)\(fieldName)\(replacement)"
            )
        }
    }

    @Environment(\.locale) private var locale
    @State private var languageDuplicatedAlert: LanguageDuplicateAlert?

    @Default(.firstLanguage) private var firstLanguage
    @Default(.secondLanguage) private var secondLanguage

    private var showLanguageDuplicatedAlert: Binding<Bool> {
        .init {
            languageDuplicatedAlert != nil
        } set: { newValue in
            if !newValue {
                languageDuplicatedAlert = nil
            }
        }
    }
}

#Preview {
    TranslationTab()
}
