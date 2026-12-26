//
//  QueryResult+Youdao.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/8.
//  Copyright © 2025 izual. All rights reserved.
//

import Defaults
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
        let sections = YoudaoSections()
        updateCollinsAndExamples(dictV4: model, wordResult: sections)
        youdaoSections = sections.collinsSenses != nil || sections.exampleSentences != nil ? sections : nil
        if entry.parts?.isEmpty == false || entry.simpleWords?.isEmpty == false || youdaoSections != nil {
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

// MARK: - Collins and example sentences

extension QueryResult {
    /// At most this many Collins senses and example sentences are shown, to keep the card short.
    static let maxCollinsSenses = 3
    static let maxExampleSentences = 3

    /// Splits a Collins `tran` such as `If something declines, it becomes less…. 下降`
    /// into the English definition and the trailing Chinese gloss, if any.
    static func splitCollinsTranslation(_ text: String) -> (definition: String, meaning: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The gloss starts with a Han character or an opening bracket, such as `（使）下降`, so a figure
        // or punctuation ending the definition (`the number 5. 五`) stays in the definition.
        let pattern = #"\s([\p{Han}（(【\[][^A-Za-z<>]*)$"#
        guard let range = trimmed.range(of: pattern, options: .regularExpression) else {
            return (trimmed, nil)
        }
        let meaning = trimmed[range].trimmingCharacters(in: .whitespacesAndNewlines)
        let definition = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return (definition, meaning.isEmpty ? nil : meaning)
    }

    /// Fills the Collins senses and bilingual examples that the word detail response already carries.
    ///
    /// Both sections are kept whatever the settings say; `YoudaoSections.visibleCollinsSenses`
    /// and `visibleExampleSentences` apply the toggles when the card is rendered.
    func updateCollinsAndExamples(dictV4 model: YoudaoDictResponseV4, wordResult: YoudaoSections) {
        if let entries = model.collins?.collinsEntries {
            var senses: [EZCollinsSense] = []
            collect: for entry in entries {
                if wordResult.collinsStar == 0, let star = entry.star.flatMap(Int.init) {
                    wordResult.collinsStar = star
                }
                for item in entry.entries?.entry ?? [] {
                    for tran in item.tranEntry ?? [] {
                        guard senses.count < Self.maxCollinsSenses else { break collect }
                        guard let text = tran.tran, !text.isEmpty else { continue }
                        let parts = Self.splitCollinsTranslation(text)
                        let sense = EZCollinsSense()
                        sense.partOfSpeech = tran.posEntry?.pos
                        sense.register = tran.register?.value
                        sense.meaning = parts.meaning
                        sense.definition = parts.definition
                        // One example per sense keeps three senses readable at a glance.
                        if let example = tran.examSents?.sent?.first(where: { $0.engSent?.isEmpty == false }),
                           let english = example.engSent {
                            sense.examples = [EZExampleSentence(text: english, translation: example.chnSent)]
                        }
                        senses.append(sense)
                    }
                }
            }
            if !senses.isEmpty {
                wordResult.collinsSenses = senses
            }
        }

        if let pairs = model.blngSentsPart?.sentencePair {
            let examples = pairs.prefix(Self.maxExampleSentences).compactMap { pair -> EZExampleSentence? in
                guard let text = pair.sentenceEng ?? pair.sentence, !text.isEmpty else { return nil }
                return EZExampleSentence(text: text, translation: pair.sentenceTranslation)
            }
            if !examples.isEmpty {
                wordResult.exampleSentences = examples
            }
        }
    }
}

// MARK: - YoudaoSections

final class YoudaoSections {
    /// Collins frequency band, 1–5 stars; 0 when unknown.
    var collinsStar: Int = 0
    /// Senses from the Collins English-Chinese dictionary, in dictionary order.
    var collinsSenses: [EZCollinsSense]?
    /// Bilingual example sentences for the queried word.
    var exampleSentences: [EZExampleSentence]?

    /// Collins senses to render now, or `nil` while the Youdao Collins section is turned off.
    ///
    /// The parser always keeps `collinsSenses`, so an open card can hide and restore the section
    /// when the setting changes, without another lookup.
    var visibleCollinsSenses: [EZCollinsSense]? {
        Defaults[.youdaoShowCollins] ? collinsSenses : nil
    }

    /// Example sentences to render now, or `nil` while the Youdao example section is turned off.
    var visibleExampleSentences: [EZExampleSentence]? {
        Defaults[.youdaoShowExampleSentences] ? exampleSentences : nil
    }
}

// MARK: - EZExampleSentence

/// An example sentence with its translation.
///
/// `text` may contain `<b>` tags around the queried word, as Youdao and Collins mark it.
@objcMembers
class EZExampleSentence: NSObject {
    // MARK: Lifecycle

    init(text: String, translation: String?) {
        self.text = text
        self.translation = translation
    }

    // MARK: Internal

    let text: String
    let translation: String?
}

// MARK: - EZCollinsSense

/// One numbered sense of a Collins English-Chinese entry.
@objcMembers
class EZCollinsSense: NSObject {
    /// Collins grammar code, such as `V-I` or `N-COUNT`.
    var partOfSpeech: String?
    /// Register label such as `正式` (formal).
    var register: String?
    /// Short Chinese gloss, such as `下降`.
    var meaning: String?
    /// The English definition, which may contain `<b>` tags.
    var definition: String = ""
    var examples: [EZExampleSentence] = []
}
