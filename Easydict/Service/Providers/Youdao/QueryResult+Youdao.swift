//
//  QueryResult+Youdao.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/8.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

extension QueryResult {
    /// Keep the provider response for diagnostics and publish a single, complete entry.
    func update(dictV4 model: YoudaoDictResponseV4) {
        raw = model
        var entry = DictionaryEntry()

        if let word = model.ec?.word {
            entry.phonetics = pronunciations(for: word)
            let parts = (word.trs ?? []).compactMap { translation -> WordPart? in
                guard let meaning = translation.tran else { return nil }
                return WordPart(part: translation.pos ?? "", means: [meaning])
            }
            if !parts.isEmpty { entry.parts = parts }
            if let forms = word.wfs, !forms.isEmpty {
                entry.exchanges = forms.map {
                    WordExchange(name: $0.wf?.name ?? "", words: $0.wf?.value?.components(separatedBy: "或") ?? [])
                }
            }
            entry.tags = model.ec?.examType
        }

        if let word = model.ce?.word {
            if let phone = word.phone {
                entry.phonetics = [
                    WordPhonetic(
                        word: queryText, language: from,
                        value: phone, name: NSLocalizedString("query.dictionary.chinese_phonetic", comment: "")
                    ),
                ]
            }
            let simpleWords: [SimpleWordEntry] = (word.trs ?? []).compactMap {
                let text = ($0.text ?? "").trim()
                let trimmedMeaning = $0.tran?.trim() ?? ""
                let meanings = trimmedMeaning.isEmpty ? [] : [trimmedMeaning]
                guard !text.isEmpty || !meanings.isEmpty else { return nil }
                return SimpleWordEntry(word: text, means: meanings)
            }
            if !simpleWords.isEmpty { entry.simpleWords = simpleWords }
        }

        let webEntries = (model.webTrans?.webTranslation ?? []).compactMap { item -> SimpleWordEntry? in
            guard let key = item.key else { return nil }
            return SimpleWordEntry(word: key, means: item.trans?.compactMap(\.value))
        }
        if !webEntries.isEmpty {
            entry.simpleWords = (entry.simpleWords ?? []) + webEntries
        }
        if let translation = model.fanyi?.tran {
            translatedResults = [translation]
        }
        if entry.parts?.isEmpty == false || entry.simpleWords?.isEmpty == false {
            dictionaryEntry = entry
        }
    }

    private func pronunciations(for word: YoudaoDictResponseV4.EcWord) -> [WordPhonetic] {
        let language = from
        let voiceURL = "https://dict.youdao.com/dictvoice?audio="
        var items: [WordPhonetic] = []
        if let value = word.usphone {
            items.append(WordPhonetic(
                word: queryText, language: language, value: value,
                speakURL: word.usspeech.map { voiceURL + $0 }, accent: "us",
                name: NSLocalizedString("query.dictionary.us_phonetic", comment: "")
            ))
        }
        if let value = word.ukphone {
            items.append(WordPhonetic(
                word: queryText, language: language, value: value,
                speakURL: word.ukspeech.map { voiceURL + $0 }, accent: "uk",
                name: NSLocalizedString("query.dictionary.uk_phonetic", comment: "")
            ))
        }

        // Some proper nouns have no phonetics, but Youdao still supports US pronunciation.
        if items.isEmpty, let url = fallbackVoiceURL() {
            items.append(WordPhonetic(
                word: queryText, language: language, speakURL: url, accent: "us",
                name: NSLocalizedString("query.dictionary.us_phonetic", comment: "")
            ))
        }
        if let url = items.first(where: { $0.accent == "us" })?.speakURL {
            fromSpeakURL = url
            queryModel.audioURL = url
        }
        return items
    }

    private func fallbackVoiceURL() -> String? {
        var components = URLComponents(string: "https://dict.youdao.com/dictvoice")
        components?.queryItems = [
            URLQueryItem(name: "audio", value: queryText),
            URLQueryItem(name: "type", value: "2"),
        ]
        // Form decoders treat literal plus signs as spaces, including the ones in "C++".
        if let query = components?.percentEncodedQuery {
            components?.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
        }
        return components?.url?.absoluteString
    }
}
