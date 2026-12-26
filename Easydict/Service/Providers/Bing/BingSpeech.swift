//
//  BingSpeech.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - BingSpeech

enum BingSpeech {
    /// Generate ssml with text and language.
    /// Docs: https://learn.microsoft.com/zh-cn/azure/ai-services/speech-service/speech-synthesis-markup-structure#speak-examples
    static func ssml(text: String, language: TranslationLanguage, accent: String?) -> String {
        let voiceRate = "-10%" // bing web is -20%

        var languageVoice = BingLanguageVoice.languageVoices[language]

        /// Handle xml special characters, like ' < &
        /// Ref: https://learn.microsoft.com/zh-cn/azure/ai-services/speech-service/speech-synthesis-markup-structure#special-characters
        /// 1000 Chinese characters, is about 1MB, duration 4 minutes (mp3)
        /// 2000 Chinese characters, is about 1.9MB, duration 8 minutes
        /// 7000 English characters, is about 2MB, duration 8 minutes
        var trimText = text.trimToMaxLength(7000)
        // Chinese text should be shorter, long TTS will cost much time.
        if !language.requiresWordSpacing {
            trimText = text.trimToMaxLength(2000)
        }

        let escapedXMLText = trimText.escapeXMLEntities()

        // Handle uk accent
        if language == .english, accent == "uk" {
            languageVoice = BingLanguageVoice(lang: "en-GB", voiceName: "en-GB-SoniaNeural")
        }

        let lang = languageVoice?.lang ?? "en-US"
        let voiceName = languageVoice?.voiceName ?? "en-US-JennyNeural"

        let ssml = """
        <speak version="1.0" xml:lang='\(lang)'>\
        <voice name='\(voiceName)'>\
        <prosody rate='\(voiceRate)'>\(escapedXMLText)</prosody>\
        </voice>\
        </speak>
        """

        return ssml
    }
}

extension String {
    fileprivate func escapeXMLEntities() -> String {
        var result = self
        result = result.replacingOccurrences(of: "&", with: "&amp;")
        result = result.replacingOccurrences(of: "<", with: "&lt;")
        result = result.replacingOccurrences(of: ">", with: "&gt;")
        result = result.replacingOccurrences(of: "'", with: "&apos;")
        result = result.replacingOccurrences(of: "\"", with: "&quot;")
        return result
    }
}
