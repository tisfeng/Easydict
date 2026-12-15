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
    case youdao = "Youdao"
    case bing = "Bing"
    case google = "Google"
    case baidu = "Baidu"
    case apple = "Apple"
}

// MARK: CustomLocalizedStringResourceConvertible

extension TTSServiceType: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        switch self {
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
