//
//  TranslationTab.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - TranslationTab

/// Primary settings tab for translation languages, automatic query behavior, and shortcuts.
struct TranslationTab: View {
    var body: some View {
        Form {
            Section {
                PreferredLanguagesView()
                SheetChevronRow("language.common", width: .compact, height: 470) {
                    CommonLanguagesSheet()
                }
            } header: {
                Text("setting.general.query_language.header")
            }

            Section {
                ShortcutRows(actions: [.inputTranslate, .selectTranslate, .pasteboardTranslate])

                SheetChevronRow("setting.shortcuts.all", height: 580) {
                    TranslationShortcutsSheet()
                }
            } header: {
                Text("shortcut.title")
            }

            Section {
                SheetChevronRow("setting.translation.sheet.window_and_display") {
                    WindowDisplaySheet()
                }

                SheetChevronRow("setting.translation.sheet.language_and_speech") {
                    LanguageAndSpeechSheet()
                }

                SheetChevronRow("setting.translation.sheet.behavior_and_processing") {
                    TranslationBehaviorSheet()
                }
            } header: {
                Text("setting.advanced")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - PreferredLanguagesView

private struct PreferredLanguagesView: View {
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
            // Hidden for pairs it cannot affect; the saved value is kept for when the pair applies again.
            if LanguagePreferences.canTreatChineseVariantsAsSameLanguage(pair: [firstLanguage, secondLanguage]) {
                Toggle(
                    "setting.general.language.treat_chinese_variants_as_same_language",
                    isOn: $treatChineseVariantsAsSameLanguage
                )
            }
        }
        .onChange(of: firstLanguage) { oldValue, newValue in
            if newValue == secondLanguage {
                secondLanguage = oldValue
                languageDuplicatedAlert = .init(
                    duplicatedLanguage: newValue, setField: .second, setLanguage: oldValue
                )
            }
        }
        .onChange(of: secondLanguage) { oldValue, newValue in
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
            Button(I18nHelper.localizedString("common.ok")) {}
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
    @Default(.treatChineseVariantsAsSameLanguage) private var treatChineseVariantsAsSameLanguage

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

// MARK: - CommonLanguagesSheet

private struct CommonLanguagesSheet: View {
    // MARK: Internal

    var body: some View {
        let languages = customLanguages ?? LanguagePreferences.defaultCommon
        let remaining = LanguagePreferences.remainingLanguages(excluding: languages, locale: locale)
        VStack(alignment: .leading, spacing: 12) {
            Text("language.common.description")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(languages, id: \.self) { language in
                    HStack {
                        Image(systemSymbol: .line3Horizontal)
                            .foregroundStyle(.secondary)
                        label(language)
                        Spacer()
                        Button {
                            customLanguages = languages.filter { $0 != language }
                        } label: {
                            Image(systemSymbol: .minusCircle)
                        }
                        .buttonStyle(.borderless)
                        .help("language.common.remove")
                    }
                    .contentShape(Rectangle())
                }
                .onMove { source, destination in
                    var reordered = languages
                    reordered.move(fromOffsets: source, toOffset: destination)
                    customLanguages = reordered
                }
            }
            .listStyle(.inset)
            .border(.separator)
            HStack {
                Menu("language.common.add") {
                    ForEach(remaining, id: \.self) { language in
                        Button { customLanguages = languages + [language] } label: {
                            label(language)
                        }
                    }
                }
                .fixedSize()
                .disabled(remaining.isEmpty)
                Spacer()
                Button("language.common.reset") { customLanguages = nil }
                    .disabled(customLanguages == nil)
            }
        }
        .padding(20)
    }

    // MARK: Private

    @Environment(\.locale) private var locale

    @Default(.commonLanguages) private var customLanguages

    private func label(_ language: TranslationLanguage) -> Text {
        Text(verbatim: "\(language.flagEmoji) \(language.localizedName(in: locale))")
    }
}

#Preview {
    TranslationTab()
}
