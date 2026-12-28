//
//  AppleSpeechService.swift
//  Easydict
//
//  Created by tisfeng on 2025/6/21.
//  Copyright © 2025 izual. All rights reserved.
//

import AVFoundation

// MARK: - AppleSpeechService

enum AppleSpeechService {
    // MARK: Internal

    static func utterance(for text: String, language: TranslationLanguage) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        let locale = AppleLanguageMapper.shared.supportedLanguages[language] ?? "en_US"
        let tag = locale.replacingOccurrences(of: "_", with: "-")
        let identifiers = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == tag }
            .map(\.identifier)
        utterance.voice = preferredVoiceIdentifier(from: identifiers)
            .flatMap { AVSpeechSynthesisVoice(identifier: $0) }
            ?? AVSpeechSynthesisVoice(language: tag)
            ?? AVSpeechSynthesisVoice(language: "en-US")

        if language == .english {
            // AVSpeechUtterance uses a relative rate instead of words per minute.
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.85
        }
        return utterance
    }

    static func preferredVoiceIdentifier(from identifiers: [String]) -> String? {
        identifiers.max { voicePriority(for: $0) < voicePriority(for: $1) }
    }

    // MARK: Private

    private static func voicePriority(for identifier: String) -> Int {
        if identifier.contains("premium") { return 3 }
        if identifier.contains("enhanced") { return 2 }
        if identifier.contains("compact") { return 1 }
        return 0
    }
}
