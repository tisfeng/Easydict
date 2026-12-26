//
//  ConfigurationObserver.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine
import Defaults

final class ConfigurationObserver {
    // MARK: Lifecycle

    init() {
        observe(.firstLanguage) { Self.log("first_language", $0.rawValue) }
        observe(.secondLanguage) { Self.log("second_language", $0.rawValue) }

        observe(.autoShowQueryIcon) { value in
            EventMonitor.shared.addBothMonitor(value)
            Self.log("auto_select_sext", value)
        }
        observe(.autoShowQueryIconExcludedLanguages) { values in
            let languages = values.sorted { $0.rawValue < $1.rawValue }
            Self.log("auto_show_query_icon_excluded_languages", languages.formattedDescription)
        }
        observe(.autoShowQueryIconMinTextLength) { Self.log("auto_show_query_icon_min_text_length", $0) }
        observe(.enableForceGetSelectedText) { Self.log("force_get_selected_text", $0) }
        observe(.clickQuery) { Self.log("click_query", $0) }
        observe(.hideMainWindow) { value in
            if value {
                MainActor.assumeIsolated { QueryWindowManager.shared.destroyMainWindow() }
            }
            Self.log("hide_main_window", value)
        }

        observe(.autoQueryOCRText) { Self.log("auto_query_ocr_text", $0) }
        observe(.autoQuerySelectedText) { Self.log("auto_query_selected_text", $0) }
        observe(.autoQueryPastedText) { Self.log("auto_query_pasted_text", $0) }
        observe(.autoPlayAudio) { Self.log("auto_play_word_audio", $0) }
        observe(.pronunciation) { Self.log("english_pronunciation", $0.rawValue) }
        observe(.autoCopySelectedText) { Self.log("auto_copy_selected_text", $0) }
        observe(.autoCopyOCRText) { Self.log("auto_copy_ocr_text", $0) }
        observe(.autoCopyFirstTranslatedText) { Self.log("auto_copy_first_translated_text", $0) }

        observe(.languageDetectOptimize) { Self.log("detect_optimize", $0.rawValue) }
        observe(.defaultTTSServiceType) { Self.log("tts", $0.rawValue) }

        observe(.showGoogleQuickLink) { value in
            NotificationCenter.default.post(name: .linkButtonUpdated, object: nil)
            Self.log("show_google_link", value)
        }
        observe(.showEudicQuickLink) { value in
            NotificationCenter.default.post(name: .linkButtonUpdated, object: nil)
            Self.log("show_eudic_link", value)
        }
        observe(.showAppleDictionaryQuickLink) { value in
            NotificationCenter.default.post(name: .linkButtonUpdated, object: nil)
            Self.log("show_apple_dictionary_link", value)
        }
        observe(.showQuickActionButton) { value in
            NotificationCenter.default.post(name: .linkButtonUpdated, object: nil)
            Self.log("showSettingQuickLink", value)
        }
        observe(.showScreenshotOCRQuickLink) { value in
            NotificationCenter.default.post(name: .linkButtonUpdated, object: nil)
            Self.log("show_screenshot_ocr_link", value)
        }

        observe(.hideMenuBarIcon) { Self.log("hide_menu_bar_icon", $0) }
        observe(.fixedWindowPosition) { Self.log("show_fixed_window_position", $0.rawValue) }
        observe(.mouseSelectTranslateWindowType) { Self.log("show_mouse_window_type", $0.rawValue) }
        observe(.shortcutSelectTranslateWindowType) { Self.log("show_shortcut_window_type", $0.rawValue) }

        observe(.allowCrashLog, options: [.initial]) { value in
            AnalyticsService.setCrashEnabled(value)
            Self.log("allow_crash_log", value)
        }
        observe(.allowAnalytics) { Self.log("allow_analytics", $0) }
        observe(.clearQueryWhenInputTranslate) { Self.log("clear_input", $0) }
        observe(.fontSizeOptionIndex) { _ in
            NotificationCenter.default.post(name: .didChangeFontSize, object: nil)
        }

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
                .screenshotOCRShortcut,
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

    // MARK: Private

    private var cancellables: Set<AnyCancellable> = []

    private static func log(_ name: String, _ value: Any) {
        AnalyticsService.logEvent(withName: "settings", parameters: [name: value])
    }

    private func observe<Value: Defaults.Serializable & Equatable>(
        _ key: Defaults.Key<Value>,
        options: Defaults.ObservationOptions = [],
        onChange: @escaping (Value) -> ()
    ) {
        Defaults.publisher(key, options: options)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in onChange(Defaults[key]) }
            .store(in: &cancellables)
    }
}
