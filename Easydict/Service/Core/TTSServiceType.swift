//
//  TTSServiceType.swift
//  Easydict
//
//  Created by 戴藏龙 on 2024/1/13.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - TTSServiceType

enum TTSServiceType: String, CaseIterable {
    case offline = "Offline"
    case youdao = "Youdao"
    case bing = "Bing"
    case google = "Google"
    case baidu = "Baidu"
    case apple = "Apple"

    // MARK: Internal

    static func migratePreferencesIfNeeded() {
        guard !Defaults[.migratedUniversalFallback] else { return }
        if !Defaults[.migratedSpeechServices] { migrateLegacySpeechServices() }
        // A hidden fallback was never consent to send online failures to another provider.
        let primary = Defaults[.defaultTTSServiceType]
        if primary != .offline {
            Defaults[.fallbackTTSService] = primary == .apple ? .offline : .apple
        }
        Defaults[.migratedUniversalFallback] = true
    }

    /// Explicit requests skip word preferences. Apple is the final local fallback.
    static func playbackOrder(
        for request: Pronunciation,
        primary: Self,
        fallback: Self,
        englishWord: Self?,
        explicit: Self? = nil
    )
        -> [Self] {
        var services = [Self]()
        func add(_ service: Self) {
            guard !services.contains(service) else { return }
            if service == .offline, !request.supportsOffline(preferBritish: false) { return }
            services.append(service)
        }
        if let explicit {
            add(explicit)
            // Explicit local CLI requests must never send text to an online provider.
            if explicit != .offline, explicit != .apple { add(primary == .offline ? fallback : primary) }
        } else {
            if let englishWord, request.text.isEnglishWord(withLanguage: request.language) {
                add(englishWord)
            }
            add(primary)
            add(fallback)
        }
        add(.apple)
        return services
    }

    // MARK: Private

    private static func migrateLegacySpeechServices() {
        let stored = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
        let legacy = stored?["EZConfiguration_kDefaultTTSServiceTypeKey"] as? String
        let service = legacy.flatMap(Self.init(rawValue:)) ?? .youdao
        let offline = stored?["offlineSpeech"] as? Bool ?? true
        let preferYoudao = stored?["EZConfiguration_kPreferYoudaoTTSForEnglishWordKey"] as? Bool
        Defaults[.defaultTTSServiceType] = offline ? .offline : service
        Defaults[.fallbackTTSService] = service
        // Existing offline users must opt in before words are sent to Youdao.
        let useYoudao = preferYoudao ?? (!offline || Defaults[.firstLaunch])
        Defaults[.englishWordTTSService] = useYoudao ? .youdao : nil
        Defaults[.migratedSpeechServices] = true
    }
}

// MARK: CustomLocalizedStringResourceConvertible

extension TTSServiceType: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .offline:
            "setting.tts_service.options.mili"
        case .youdao:
            "setting.tts_service.options.youdao"
        case .bing:
            "setting.tts_service.options.bing"
        case .google:
            "setting.tts_service.options.google"
        case .baidu:
            "setting.tts_service.options.baidu"
        case .apple:
            "setting.tts_service.options.apple"
        }
    }
}

// MARK: Defaults.Serializable

extension TTSServiceType: Defaults.Serializable {}
