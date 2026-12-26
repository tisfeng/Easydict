//
//  LocalizationTests.swift
//  EasydictTests
//
//  Created by Ali Nawaz on 2026/10/26.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import SwiftUI
import Testing

@Suite("Interface Localization", .tags(.unit))
struct LocalizationTests {
    @Test("Regional Urdu locales use the shared interface locale", arguments: ["ur", "ur-PK", "ur-IN"])
    func regionalUrduLocale(identifier: String) {
        #expect(Locale(identifier: identifier).languageType == .urdu)
    }

    @Test(
        "Brazilian Portuguese locales match by language region even with formatting overrides",
        arguments: ["pt-BR", "pt_BR", "pt-BR-u-rg-uszzzz"]
    )
    func brazilianPortugueseLocale(identifier: String) {
        #expect(Locale(identifier: identifier).languageType == .brazilianPortuguese)
    }

    @Test(
        "Non-Brazilian Portuguese locales do not match Brazilian Portuguese",
        arguments: ["pt", "pt-PT", "pt-PT-u-rg-brzzzz"]
    )
    func nonBrazilianPortugueseLocale(identifier: String) {
        #expect(Locale(identifier: identifier).languageType == nil)
    }

    @Test("All non-English interface languages bundle Localizable and InfoPlist catalogs")
    func bundledLocalizationCatalogs() throws {
        let appBundle = Bundle(for: I18nHelper.self)
        for language in AppLanguage.allCases where language != .english {
            let path = try #require(appBundle.path(forResource: language.rawValue, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            #expect(bundle.path(forResource: "Localizable", ofType: "strings") != nil)
            #expect(bundle.path(forResource: "InfoPlist", ofType: "strings") != nil)
        }
    }

    @Test("A cached shortcut title follows interface language switches")
    func cachedShortcutTitle() throws {
        let title = ShortcutAction.clearInput.title
        let app = Bundle(for: I18nHelper.self)
        for language in AppLanguage.allCases + [.english] {
            let path = try #require(app.path(forResource: language.rawValue, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let expected = bundle.localizedString(forKey: title.key, value: nil, table: nil)
            #expect(I18nHelper.localizedString(title, language: language) == expected)
        }
    }

    @Test("Both Urdu catalogs are included in the application bundle")
    func bundledUrduCatalogs() throws {
        let appBundle = Bundle(for: I18nHelper.self)
        let path = try #require(appBundle.path(forResource: "ur", ofType: "lproj"))
        let urduBundle = try #require(Bundle(path: path))
        #expect(urduBundle.path(forResource: "Localizable", ofType: "strings") != nil)
        #expect(urduBundle.path(forResource: "InfoPlist", ofType: "strings") != nil)
    }

    @Test("Turkish is selectable and its catalogs are bundled")
    func turkishRegistration() throws {
        let language = AppLanguage.turkish
        #expect(AppLanguage.allCases.contains(language))
        #expect(Locale(identifier: "tr-TR").languageType == language)
        #expect(language.layoutDirection == .leftToRight)

        let appBundle = Bundle(for: I18nHelper.self)
        let path = try #require(appBundle.path(forResource: "tr", ofType: "lproj"))
        let turkishBundle = try #require(Bundle(path: path))
        #expect(turkishBundle.path(forResource: "Localizable", ofType: "strings") != nil)
        #expect(turkishBundle.path(forResource: "InfoPlist", ofType: "strings") != nil)
    }

    @Test("Interface layout follows the selected language")
    func interfaceLayoutDirection() {
        for language in AppLanguage.allCases {
            let expected: LayoutDirection = language == .urdu ? .rightToLeft : .leftToRight
            #expect(language.layoutDirection == expected)
            #expect(Locale(identifier: language.rawValue).languageType == language)
        }
    }

    @Test("Query text preserves content and natural alignment", arguments: [
        "اردو متن",
        "使用 OpenAI 翻译",
        "English (⌘C)\nاردو متن",
    ])
    @MainActor
    func naturalQueryText(text: String) {
        let textView = QueryEditor(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.updateTextAndParagraphStyle(text)
        #expect(textView.string == text)
        #expect(textView.alignment == .natural)
        #expect(textView.defaultParagraphStyle?.alignment == .natural)
        #expect(textView.defaultParagraphStyle?.baseWritingDirection == .natural)
    }
}
