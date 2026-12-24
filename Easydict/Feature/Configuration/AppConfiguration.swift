//
//  AppConfiguration.swift
//  Easydict
//
//  Created by ljk on 2024/1/2.
//  Copyright © 2024 izual. All rights reserved.
//

import AppKit
import Combine
import Defaults
import Foundation

// MARK: - LanguageDetectOptimize

enum LanguageDetectOptimize: Int, CaseIterable, Defaults.Serializable, CustomLocalizedStringResourceConvertible {
    case none = 0
    case baidu = 1
    case google = 2

    // MARK: Internal

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .none:
            "setting.general.language.language_detect_optimize.none"
        case .google:
            "setting.general.language.language_detect_optimize.google"
        case .baidu:
            "setting.general.language.language_detect_optimize.baidu"
        }
    }
}

// MARK: - EnglishPronunciation

enum EnglishPronunciation: Int {
    case uk = 1
    case us
}

// MARK: Defaults.Serializable

extension EnglishPronunciation: Defaults.Serializable {}

// MARK: CaseIterable

extension EnglishPronunciation: CaseIterable {
    public static let allCases: [EnglishPronunciation] = [.us, .uk]
}

// MARK: CustomLocalizedStringResourceConvertible

extension EnglishPronunciation: CustomLocalizedStringResourceConvertible {
    public var localizedStringResource: LocalizedStringResource {
        switch self {
        case .uk:
            "setting.general.voice.english_pronunciation.uk"
        case .us:
            "setting.general.voice.english_pronunciation.us"
        }
    }
}

// MARK: - AppConfiguration

/// Singleton class to manage application configuration settings.
/// This class uses the `Defaults` library to persist settings and provides
/// reactive updates using Combine.
class AppConfiguration {
    // MARK: Lifecycle

    private init() {
        QueryRecordManager.migrateQueryRecordsPreferenceIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            observeKeys()
        }
    }

    // MARK: Internal

    private(set) static var shared = AppConfiguration()

    @DefaultsWrapper(.firstLanguage) var firstLanguage: TranslationLanguage
    @DefaultsWrapper(.secondLanguage) var secondLanguage: TranslationLanguage
    @DefaultsWrapper(.queryFromLanguage) var fromLanguage: TranslationLanguage
    @DefaultsWrapper(.queryToLanguage) var toLanguage: TranslationLanguage
    @DefaultsWrapper(.languageDetectOptimize) var languageDetectOptimize: LanguageDetectOptimize

    @DefaultsWrapper(.autoShowQueryIcon) var autoSelectText: Bool
    @DefaultsWrapper(.autoShowQueryIconExcludedLanguages) var autoShowQueryIconExcludedLanguages: Set<
        TranslationLanguage
    >
    @DefaultsWrapper(.autoShowQueryIconMinTextLength) var autoShowQueryIconMinTextLength: Int
    @DefaultsWrapper(.enableForceGetSelectedText) var enableForceGetSelectedText: Bool
    @DefaultsWrapper(.clickQuery) var clickQuery: Bool

    @DefaultsWrapper(.mouseSelectTranslateWindowType) var mouseSelectTranslateWindowType:
        QueryWindowType
    @DefaultsWrapper(.shortcutSelectTranslateWindowType) var shortcutSelectTranslateWindowType:
        QueryWindowType
    @DefaultsWrapper(.fixedWindowPosition) var fixedWindowPosition: WindowPosition
    @DefaultsWrapper(.miniWindowPosition) var miniWindowPosition: WindowPosition
    @DefaultsWrapper(.pinWindowWhenDisplayed) var pinWindowWhenDisplayed
    @DefaultsWrapper(.hideMainWindow) var hideMainWindow: Bool

    @DefaultsWrapper(.clearQueryWhenInputTranslate) var clearInput: Bool
    @DefaultsWrapper(.keepPrevResultWhenSelectTranslateTextIsEmpty) var keepPrevResultWhenEmpty:
        Bool
    @DefaultsWrapper(.selectQueryTextWhenWindowActivate) var selectQueryTextWhenWindowActivate: Bool
    @DefaultsWrapper(.automaticallyRemoveCodeCommentSymbols) var automaticallyRemoveCodeCommentSymbols: Bool
    @DefaultsWrapper(.automaticWordSegmentation) var automaticWordSegmentation: Bool
    @DefaultsWrapper(.replaceNewlineWithSpace) var replaceNewlineWithSpace: Bool
    @DefaultsWrapper(.enableRemoveBooksExcerptInfo) var enableRemoveBooksExcerptInfo: Bool

    @DefaultsWrapper(.enableQueryRecords) var enableQueryRecords: Bool
    @DefaultsWrapper(.autoQueryOCRText) var autoQueryOCRText: Bool
    @DefaultsWrapper(.autoQuerySelectedText) var autoQuerySelectedText: Bool
    @DefaultsWrapper(.autoQueryPastedText) var autoQueryPastedText: Bool
    @DefaultsWrapper(.autoQueryWhenTextChanged) var autoQueryWhenTextChanged: Bool
    @DefaultsWrapper(.autoPlayAudio) var autoPlayAudio: Bool
    @DefaultsWrapper(.pronunciation) var pronunciation: EnglishPronunciation
    @DefaultsWrapper(.preferYoudaoTTSForEnglishWord) var preferYoudaoTTSForEnglishWord: Bool

    @DefaultsWrapper(.autoCopySelectedText) var autoCopySelectedText: Bool
    @DefaultsWrapper(.autoCopyOCRText) var autoCopyOCRText: Bool
    @DefaultsWrapper(.autoCopyFirstTranslatedText) var autoCopyFirstTranslatedText: Bool

    @DefaultsWrapper(.showGoogleQuickLink) var showGoogleQuickLink: Bool
    @DefaultsWrapper(.showEudicQuickLink) var showEudicQuickLink: Bool
    @DefaultsWrapper(.showAppleDictionaryQuickLink) var showAppleDictionaryQuickLink: Bool
    @DefaultsWrapper(.showQuickActionButton) var showQuickActionButton: Bool

    @DefaultsWrapper(.appearanceType) var appearance: AppearanceType
    @DefaultsWrapper(.hideMenuBarIcon) var hideMenuBarIcon: Bool
    @DefaultsWrapper(.fontSizeOptionIndex) var fontSizeIndex: UInt
    @DefaultsWrapper(.enableMarkdownRendering) var enableMarkdownRendering: Bool

    // Advanced Tab
    @DefaultsWrapper(.enableBetaFeature) private(set) var beta: Bool
    @DefaultsWrapper(.enableYoudaoOCR) var enableYoudaoOCR: Bool
    @DefaultsWrapper(.enableCompatibilityReplace) var enableCompatibilityReplace: Bool
    @DefaultsWrapper(.forceGetSelectedTextType) var forceGetSelectedTextType:
        ForceGetSelectedTextType

    @DefaultsWrapper(.enableAppleOfflineTranslation) var enableAppleOfflineTranslation: Bool
    @DefaultsWrapper(.isScreenshotTipLayerHidden) var isScreenshotTipLayerHidden: Bool
    @DefaultsWrapper(.formerFixedScreenVisibleFrame) var formerFixedScreenVisibleFrame: CGRect
    @DefaultsWrapper(.formerMiniScreenVisibleFrame) var formerMiniScreenVisibleFrame: CGRect
    @DefaultsWrapper(.enableAnkiConnect) var enableAnkiConnect: Bool

    @DefaultsWrapper(.preferAppleScriptAPI) var preferAppleScriptAPI: Bool

    // Max window height percentage, e.g., 80 means 80% of the screen height
    @DefaultsWrapper(.maxWindowHeightPercentage) var maxWindowHeightPercentage: Int

    @DefaultsWrapper(.allowCrashLog) var allowCrashLog: Bool
    @DefaultsWrapper(.allowAnalytics) var allowAnalytics: Bool

    @ShortcutWrapper(.pinShortcut) var pinShortcutString: String
    @ShortcutWrapper(.googleShortcut) var googleShortcutString: String
    @ShortcutWrapper(.appleDictionaryShortcut) var appleDictShortcutString: String
    @ShortcutWrapper(.eudicShortcut) var eudicDictShortcutString: String

    let updater = GlobalContext.shared.updaterController.updater
    let fontSizes: [CGFloat] = [1, 1.1, 1.2, 1.3, 1.4]
    var disabledAutoSelect: Bool = false
    var isRecordingSelectTextShortcutKey: Bool = false
    var cancellables: Set<AnyCancellable> = []

    var fontSizeRatio: CGFloat {
        let safeIndex = max(0, min(Int(fontSizeIndex), fontSizes.count - 1))
        return fontSizes[safeIndex]
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            updater.automaticallyChecksForUpdates
        }
        set {
            updater.automaticallyChecksForUpdates = newValue
            logSettings(["automatically_checks_for_updates": newValue])
        }
    }

    var defaultTTSServiceType: ServiceType {
        get {
            ServiceType(rawValue: Defaults[.defaultTTSServiceType].rawValue)
        }
        set {
            Defaults[.defaultTTSServiceType] =
                TTSServiceType(rawValue: newValue.rawValue) ?? .youdao
        }
    }

    // MARK: Private

    private func observe<Value: Defaults.Serializable & Equatable>(
        _ key: Defaults.Key<Value>,
        options: Defaults.ObservationOptions = [],
        onChange: @escaping (AppConfiguration) -> ()
    ) {
        Defaults.publisher(key, options: options)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                onChange(self)
            }
            .store(in: &cancellables)
    }

    private func observeKeys() {
        observe(.firstLanguage) { $0.didSetFirstLanguage() }
        observe(.secondLanguage) { $0.didSetSecondLanguage() }

        observe(.autoShowQueryIcon) { $0.didSetAutoSelectText() }
        observe(.autoShowQueryIconExcludedLanguages) { $0.didSetAutoShowQueryIconExcludedLanguages() }
        observe(.autoShowQueryIconMinTextLength) { $0.didSetAutoShowQueryIconMinTextLength() }
        observe(.enableForceGetSelectedText) { $0.didSetForceAutoGetSelectedText() }
        observe(.clickQuery) { $0.didSetClickQuery() }
        observe(.hideMainWindow) { $0.didSetHideMainWindow() }

        observe(.autoQueryOCRText) { $0.didSetAutoQueryOCRText() }
        observe(.autoQuerySelectedText) { $0.didSetAutoQuerySelectedText() }
        observe(.autoQueryPastedText) { $0.didSetAutoQueryPastedText() }
        observe(.autoPlayAudio) { $0.didSetAutoPlayAudio() }
        observe(.pronunciation) { $0.didSetPronunciation() }
        observe(.autoCopySelectedText) { $0.didSetAutoCopySelectedText() }
        observe(.autoCopyOCRText) { $0.didSetAutoCopyOCRText() }
        observe(.autoCopyFirstTranslatedText) { $0.didSetAutoCopyFirstTranslatedText() }

        observe(.languageDetectOptimize) { $0.didSetLanguageDetectOptimize() }
        observe(.defaultTTSServiceType) { $0.didSetDefaultTTSServiceType() }

        observe(.showGoogleQuickLink) { $0.didSetShowGoogleQuickLink() }
        observe(.showEudicQuickLink) { $0.didSetShowEudicQuickLink() }
        observe(.showAppleDictionaryQuickLink) { $0.didSetShowAppleDictionaryQuickLink() }
        observe(.showQuickActionButton) { $0.didSetShowSettingQuickLink() }

        observe(.hideMenuBarIcon) { $0.didSetHideMenuBarIcon() }
        observe(.fixedWindowPosition) { $0.didSetFixedWindowPosition() }
        observe(.mouseSelectTranslateWindowType) { $0.didSetMouseSelectTranslateWindowType() }
        observe(.shortcutSelectTranslateWindowType) { $0.didSetShortcutSelectTranslateWindowType() }

        observe(.allowCrashLog, options: [.initial]) { $0.didSetAllowCrashLog() }
        observe(.allowAnalytics) { $0.didSetAllowAnalytics() }
        observe(.clearQueryWhenInputTranslate) { $0.didSetClearInput() }
        observe(.fontSizeOptionIndex) { $0.didSetFontSizeIndex() }

        Defaults.publisher(.appearanceType, options: [])
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { change in
                MainActor.assumeIsolated { NSApp.appearance = change.newValue.appKitAppearance }
            }
            .store(in: &cancellables)

        Defaults.publisher(
            keys: [
                .pinShortcut,
                .appleDictionaryShortcut,
                .googleShortcut,
                .eudicShortcut,
            ],
            options: []
        )
        .throttle(for: 0.5, scheduler: DispatchQueue.main, latest: true)
        .receive(on: DispatchQueue.main)
        .sink { _ in
            MainActor.assumeIsolated { QueryWindowManager.shared.updateWindowsTitlebarButtonsToolTip() }
        }
        .store(in: &cancellables)

        Defaults.publisher(.enableHTTPServer)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { change in
                let isOn = change.newValue
                Task {
                    await VaporServer.shared.startServer(isOn: isOn)
                }
            }
            .store(in: &cancellables)
    }
}

// MARK: - Preference Changes

extension AppConfiguration {
    private func didSetFirstLanguage() {
        logSettings(["first_language": firstLanguage.rawValue])
    }

    private func didSetSecondLanguage() {
        logSettings(["second_language": secondLanguage.rawValue])
    }

    private func didSetAutoSelectText() {
        EventMonitor.shared.addBothMonitor(autoSelectText)
        logSettings(["auto_select_sext": autoSelectText])
    }

    private func didSetAutoShowQueryIconExcludedLanguages() {
        let languages = autoShowQueryIconExcludedLanguages.sorted { $0.rawValue < $1.rawValue }
        logSettings(["auto_show_query_icon_excluded_languages": languages.formattedDescription])
    }

    private func didSetAutoShowQueryIconMinTextLength() {
        logSettings(["auto_show_query_icon_min_text_length": autoShowQueryIconMinTextLength])
    }

    private func didSetForceAutoGetSelectedText() {
        logSettings(["force_get_selected_text": enableForceGetSelectedText])
    }

    private func didSetClickQuery() {
        logSettings(["click_query": clickQuery])
    }

    private func didSetAutomaticallyChecksForUpdates() {
        logSettings(["automatically_checks_for_updates": automaticallyChecksForUpdates])
    }

    private func didSetHideMainWindow() {
        if hideMainWindow {
            MainActor.assumeIsolated { QueryWindowManager.shared.destroyMainWindow() }
        }

        logSettings(["hide_main_window": hideMainWindow])
    }

    private func didSetAutoQueryOCRText() {
        logSettings(["auto_query_ocr_text": autoQueryOCRText])
    }

    private func didSetAutoQuerySelectedText() {
        logSettings(["auto_query_selected_text": autoQuerySelectedText])
    }

    private func didSetAutoQueryPastedText() {
        logSettings(["auto_query_pasted_text": autoQueryPastedText])
    }

    private func didSetAutoPlayAudio() {
        logSettings(["auto_play_word_audio": autoPlayAudio])
    }

    private func didSetPronunciation() {
        logSettings(["english_pronunciation": pronunciation.rawValue])
    }

    private func didSetAutoCopySelectedText() {
        logSettings(["auto_copy_selected_text": autoCopySelectedText])
    }

    private func didSetAutoCopyOCRText() {
        logSettings(["auto_copy_ocr_text": autoCopyOCRText])
    }

    private func didSetAutoCopyFirstTranslatedText() {
        logSettings(["auto_copy_first_translated_text": autoCopyFirstTranslatedText])
    }

    private func didSetLanguageDetectOptimize() {
        logSettings(["detect_optimize": languageDetectOptimize.rawValue])
    }

    private func didSetDefaultTTSServiceType() {
        logSettings(["tts": defaultTTSServiceType.rawValue])
    }

    private func didSetShowGoogleQuickLink() {
        postUpdateQuickLinkButtonNotification()
        logSettings(["show_google_link": showGoogleQuickLink])
    }

    private func didSetShowEudicQuickLink() {
        postUpdateQuickLinkButtonNotification()
        logSettings(["show_eudic_link": showEudicQuickLink])
    }

    private func didSetShowAppleDictionaryQuickLink() {
        postUpdateQuickLinkButtonNotification()
        logSettings(["show_apple_dictionary_link": showAppleDictionaryQuickLink])
    }

    func didSetShowSettingQuickLink() {
        postUpdateQuickLinkButtonNotification()

        logSettings(["showSettingQuickLink": showQuickActionButton])
    }

    private func didSetHideMenuBarIcon() {
        logSettings(["hide_menu_bar_icon": hideMenuBarIcon])
    }

    private func didSetFixedWindowPosition() {
        logSettings(["show_fixed_window_position": fixedWindowPosition.rawValue])
    }

    private func didSetMouseSelectTranslateWindowType() {
        logSettings(["show_mouse_window_type": mouseSelectTranslateWindowType.rawValue])
    }

    private func didSetShortcutSelectTranslateWindowType() {
        logSettings(["show_shortcut_window_type": shortcutSelectTranslateWindowType.rawValue])
    }

    private func didSetAllowCrashLog() {
        AnalyticsService.setCrashEnabled(allowCrashLog)
        logSettings(["allow_crash_log": allowCrashLog])
    }

    private func didSetAllowAnalytics() {
        logSettings(["allow_analytics": allowAnalytics])
    }

    private func didSetClearInput() {
        logSettings(["clear_input": clearInput])
    }

    private func didSetFontSizeIndex() {
        NotificationCenter.default.post(name: .didChangeFontSize, object: nil)
    }
}

extension AppConfiguration {
    private func postUpdateQuickLinkButtonNotification() {
        let notification = Notification(name: Notification.Name.linkButtonUpdated, object: nil)
        NotificationCenter.default.post(notification)
    }

    private func logSettings(_ parameters: [String: Any]) {
        AnalyticsService.logEvent(withName: "settings", parameters: parameters)
    }
}
