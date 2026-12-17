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
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                FirstAndSecondLanguageSettingView()
                if Self.canTreatChineseVariantsAsSameLanguage(first: firstLanguage, second: secondLanguage) {
                    Toggle(
                        "setting.general.language.treat_chinese_variants_as_same_language",
                        isOn: $treatChineseVariantsAsSameLanguage
                    )
                }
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

    /// Matches the routing rule: only a Chinese first language paired with a non-Chinese second language can use it.
    /// Hiding the row keeps the saved value for when the pair becomes applicable again.
    static func canTreatChineseVariantsAsSameLanguage(first: Language, second: Language) -> Bool {
        let chineseVariants: [Language] = [.simplifiedChinese, .traditionalChinese]
        return chineseVariants.contains(first) && !chineseVariants.contains(second)
    }

    // MARK: Private

    @Default(.firstLanguage) private var firstLanguage
    @Default(.secondLanguage) private var secondLanguage
    @Default(.treatChineseVariantsAsSameLanguage) private var treatChineseVariantsAsSameLanguage
}

// MARK: - FirstAndSecondLanguageSettingView

private struct FirstAndSecondLanguageSettingView: View {
    // MARK: Internal

    var body: some View {
        Group {
            Picker("setting.general.language.first_language", selection: $firstLanguage) {
                ForEach(Language.allAvailableOptions, id: \.rawValue) { option in
                    Text(verbatim: "\(option.flagEmoji) \(option.localizedName)")
                        .tag(option)
                }
            }
            Picker("setting.general.language.second_language", selection: $secondLanguage) {
                ForEach(Language.allAvailableOptions, id: \.rawValue) { option in
                    Text(verbatim: "\(option.flagEmoji) \(option.localizedName)")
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
            "setting.general.language.duplicated_alert.title",
            isPresented: showLanguageDuplicatedAlert,
            presenting: languageDuplicatedAlert
        ) { _ in
        } message: { alert in
            Text(alert.description)
        }
    }

    // MARK: Private

    private struct LanguageDuplicateAlert: CustomStringConvertible {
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

        let duplicatedLanguage: Language
        let setField: Field
        let setLanguage: Language

        var description: String {
            String(
                localized:
                "setting.general.language.duplicated_alert \(duplicatedLanguage.localizedName)\(String(localized: setField.localizedStringResource))\(setLanguage.localizedName)"
            )
        }
    }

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
