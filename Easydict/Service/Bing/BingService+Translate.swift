//
//  BingService+Translate.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

extension BingService {
    // MARK: - Bing Translate

    func bingTranslate(
        _ text: String,
        useDictQuery: Bool,
        from: TranslationLanguage,
        to: TranslationLanguage,
        retryOnInvalidToken: Bool = true,
        queryGeneration: UInt? = nil,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        updateResultLock.lock()
        defer { updateResultLock.unlock() }
        let generation = queryGeneration ?? QueryService.queryGeneration ?? resultGeneration
        guard generation == resultGeneration, !Task.isCancelled else {
            completion(QueryResult(), CancellationError())
            return
        }
        isDictQueryResult = false

        if useDictQuery {
            bingClient.translateTextFromDict(text: text) { [weak self] json, error in
                guard let self = self else {
                    completion(QueryResult(), CancellationError())
                    return
                }

                updateResultLock.lock()
                defer { updateResultLock.unlock() }
                guard resultGeneration == generation, !(error is CancellationError) else {
                    completion(QueryResult(), CancellationError())
                    return
                }

                parseBingDictTranslate(json, word: text) { dictResult, dictError in
                    if error is CancellationError || dictError is CancellationError {
                        completion(QueryResult(), CancellationError())
                    } else if error != nil || dictError != nil {
                        self.bingTranslate(
                            text,
                            useDictQuery: false,
                            from: from,
                            to: to,
                            queryGeneration: generation,
                            completion: completion
                        )
                    } else {
                        self.isDictQueryResult = true
                        completion(dictResult, nil)
                    }
                }
            }
            return
        }

        let trimmedText = maxTextLength(text, fromLanguage: from)
        let fromCode = languageCode(forLanguage: from) ?? ""
        let toCode = languageCode(forLanguage: to) ?? ""

        bingClient.translateText(
            text: trimmedText,
            from: fromCode,
            to: toCode
        ) { [weak self] translateData, lookupData, translateError, lookupError in
            guard let self = self else {
                completion(QueryResult(), CancellationError())
                return
            }

            updateResultLock.lock()
            defer { updateResultLock.unlock() }
            guard resultGeneration == generation,
                  !(translateError is CancellationError),
                  !(lookupError is CancellationError)
            else {
                completion(QueryResult(), CancellationError())
                return
            }

            if let translateError = translateError {
                result.error = QueryError(type: .api, message: translateError.localizedDescription)
                logError("bing translate error: \(translateError)")
                completion(result, translateError)
                return
            }

            var needRetry = false
            let error = processTranslateResult(
                translateData,
                text: trimmedText,
                from: from,
                to: to,
                needRetry: &needRetry
            )

            if retryOnInvalidToken, needRetry {
                bingTranslate(
                    text,
                    useDictQuery: false,
                    from: from,
                    to: to,
                    retryOnInvalidToken: false,
                    queryGeneration: generation,
                    completion: completion
                )
                return
            }

            if let error = error {
                result.error = QueryError(type: .api, message: error.localizedDescription)
                completion(result, error)
                return
            }

            if let lookupError = lookupError {
                logError("bing lookup error: \(lookupError)")
            } else {
                processWordSimpleWordAndPart(lookupData)
            }

            completion(result, nil)
        }
    }

    // MARK: - Process Translate Result

    private func processTranslateResult(
        _ translateData: Data?,
        text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        needRetry: inout Bool
    )
        -> Error? {
        guard let translateData = translateData, !translateData.isEmpty else {
            return QueryError(type: .api, message: "bing translate data is empty")
        }

        guard let json = try? JSONSerialization.jsonObject(with: translateData),
              let jsonArray = json as? [[String: Any]]
        else {
            var message = "bing json parse failed"
            if let dict = try? JSONSerialization.jsonObject(with: translateData) as? [String: Any] {
                // Through testing, 205 should be token invalid, need to re-fetch token
                if let statusCode = dict["statusCode"] as? Int, statusCode == 205 {
                    message = "token invalid, please try again or restart the app."
                    bingClient.reset()
                    needRetry = true
                }
            }
            return QueryError(type: .api, message: message)
        }

        // Parse translate model
        let translateModels = jsonArray.compactMap { dict -> BingTranslateModel? in
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let model = try? JSONDecoder().decode(BingTranslateModel.self, from: data)
            else { return nil }
            return model
        }

        guard let translateModel = translateModels.first else {
            return QueryError(type: .api, message: "bing translate parse failed")
        }

        // Phonetic
        if jsonArray.count >= 2,
           let secondDict = jsonArray[safe: 1],
           let inputTransliteration = secondDict["inputTransliteration"] as? String {
            let fromLanguage = result.from
            if fromLanguage.isShortWord(text) {
                let phonetic = WordPhonetic(
                    word: text, language: fromLanguage, value: inputTransliteration,
                    name: fromLanguage == .english
                        ? String(localized: "query.dictionary.us_phonetic", bundle: I18nHelper.shared.localizedBundle)
                        : String(
                            localized: "query.dictionary.chinese_phonetic",
                            bundle: I18nHelper.shared.localizedBundle
                        )
                )
                if result.dictionaryEntry == nil {
                    result.dictionaryEntry = DictionaryEntry()
                }
                result.dictionaryEntry?.phonetics = [phonetic]
            }
        }

        result.raw = translateData as NSData
        result.translatedResults = translateModel.translations?.compactMap { $0.text }

        return nil
    }

    // MARK: - Process Word Simple Word and Part

    private func processWordSimpleWordAndPart(_ lookupData: Data?) {
        guard let lookupData = lookupData,
              let json = try? JSONSerialization.jsonObject(with: lookupData),
              let jsonArray = json as? [[String: Any]]
        else { return }

        let lookupModels = jsonArray.compactMap { dict -> BingLookupModel? in
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let model = try? JSONDecoder().decode(BingLookupModel.self, from: data)
            else { return nil }
            return model
        }

        guard let lookupModel = lookupModels.first else { return }

        var wordResult = result.dictionaryEntry ?? DictionaryEntry()

        // Group by posTag
        var tags: [String: [BingLookupTranslation]] = [:]
        for translation in lookupModel.translations ?? [] {
            guard let posTag = translation.posTag else { continue }
            if tags[posTag] == nil {
                tags[posTag] = []
            }
            tags[posTag]?.append(translation)
        }

        // Chinese to English
        let fromLang = result.from
        let toLang = result.to
        if fromLang == .simplifiedChinese || fromLang == .traditionalChinese,
           toLang == .english {
            var simpleWords: [SimpleWordEntry] = []
            for (key, translations) in tags {
                for model in translations {
                    simpleWords.append(SimpleWordEntry(
                        word: model.displayTarget ?? "", part: key.lowercased(),
                        means: model.backTranslations?.compactMap { $0.displayText }
                    ))
                }
            }
            if !simpleWords.isEmpty {
                wordResult.simpleWords = simpleWords
            }
        } else {
            var parts: [WordPart] = []
            for (key, translations) in tags {
                parts.append(WordPart(part: key.lowercased(), means: translations.compactMap { $0.displayTarget }))
            }
            if !parts.isEmpty {
                wordResult.parts = parts
            }
        }

        if wordResult.parts?.isEmpty == false || wordResult.simpleWords?.isEmpty == false {
            result.dictionaryEntry = wordResult
        }
    }

    // MARK: - Parse Bing Dict Translate

    private func parseBingDictTranslate(
        _ json: [String: Any]?,
        word: String,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        guard let json = json else {
            completion(result, QueryError(type: .api, message: "bing dict json is nil"))
            return
        }

        guard let value = json["value"] as? [[String: Any]], !value.isEmpty else {
            completion(result, QueryError(type: .api, message: "bing dict value is empty"))
            return
        }

        guard let meaningGroups = value.first?["meaningGroups"] as? [[String: Any]], !meaningGroups.isEmpty else {
            completion(result, QueryError(type: .api, message: "bing dict translate meaning groups is empty"))
            return
        }

        var parsedData = BingDictParsedData()
        let audioUrl = value.first?["pronunciationAudio"] as? [String: Any]

        for meaningGroup in meaningGroups {
            parseMeaningGroup(meaningGroup, word: word, audioUrl: audioUrl, into: &parsedData)
        }

        let wordResult = parsedData.entry
        result.dictionaryEntry = wordResult

        // Bing does not return a separate translation for dictionary lookups.
        if let translateResult = wordResult.parts?.first?.means.first,
           !translateResult.isEmpty {
            result.translatedResults = [translateResult]
        }

        result.raw = json as NSDictionary
        completion(result, nil)
    }

    // MARK: - Parse Meaning Group

    private func parseMeaningGroup(
        _ meaningGroup: [String: Any],
        word: String,
        audioUrl: [String: Any]?,
        into data: inout BingDictParsedData
    ) {
        guard let partOfSpeech = meaningGroup["partsOfSpeech"] as? [[String: Any]],
              !partOfSpeech.isEmpty,
              let name = partOfSpeech.first?["name"] as? String,
              let description = partOfSpeech.first?["description"] as? String,
              let meanings = meaningGroup["meanings"] as? [[String: Any]],
              !meanings.isEmpty
        else { return }

        let richDefinitions = meanings.first?["richDefinitions"] as? [[String: Any]]
        let fragments = richDefinitions?.first?["fragments"] as? [[String: Any]]

        switch description {
        case "发音":
            if let phonetic = parsePhonetic(name: name, word: word, fragments: fragments, audioUrl: audioUrl) {
                data.phonetics.append(phonetic)
            }
        case "快速释义":
            data.parts.append(parsePart(name: name, fragments: fragments))
        case "词组":
            data.simpleWords.append(contentsOf: parsePhrases(richDefinitions: richDefinitions))
        case "分类词典":
            parseSynonymsAndAntonyms(meanings: meanings, name: name, into: &data)
        case "搭配":
            data.collocation.append(parsePart(name: name, fragments: fragments))
        default:
            break
        }

        if name == "变形" {
            data.exchanges.append(contentsOf: parseExchanges(fragments: fragments))
        }
    }

    // MARK: - Parse Phonetic

    private func parsePhonetic(
        name: String,
        word: String,
        fragments: [[String: Any]]?,
        audioUrl: [String: Any]?
    )
        -> WordPhonetic? {
        guard name == "US" || name == "UK" else { return nil }

        let contentUrl = audioUrl?["contentUrl"] as? String
        return WordPhonetic(
            word: word, language: .english, value: fragments?.first?["text"] as? String,
            speakURL: name == "US" ? contentUrl : contentUrl?.replacingOccurrences(of: "tom", with: "george"),
            accent: name,
            name: name == "US"
                ? String(localized: "query.dictionary.us_phonetic", bundle: I18nHelper.shared.localizedBundle)
                : String(localized: "query.dictionary.uk_phonetic", bundle: I18nHelper.shared.localizedBundle)
        )
    }

    // MARK: - Parse Part

    private func parsePart(name: String, fragments: [[String: Any]]?) -> WordPart {
        WordPart(part: name, means: fragments?.compactMap { $0["text"] as? String } ?? [])
    }

    // MARK: - Parse Phrases

    private func parsePhrases(richDefinitions: [[String: Any]]?) -> [SimpleWordEntry] {
        var simpleWords: [SimpleWordEntry] = []
        for richDefinition in richDefinitions ?? [] {
            guard let examples = richDefinition["examples"] as? [String], examples.count == 2 else { continue }
            simpleWords.append(SimpleWordEntry(
                word: examples.first ?? "", means: examples.last?.components(separatedBy: ";")
            ))
        }
        return simpleWords
    }

    // MARK: - Parse Synonyms and Antonyms

    private func parseSynonymsAndAntonyms(
        meanings: [[String: Any]],
        name: String,
        into data: inout BingDictParsedData
    ) {
        let synonymMeans = (meanings.first?["synonyms"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        let antonymMeans = (meanings.first?["antonyms"] as? [[String: Any]])?.compactMap { $0["name"] as? String }

        if let synonymMeans = synonymMeans, !synonymMeans.isEmpty {
            data.synonyms.append(WordPart(part: name, means: synonymMeans))
        }

        if let antonymMeans = antonymMeans, !antonymMeans.isEmpty {
            data.antonyms.append(WordPart(part: name, means: antonymMeans))
        }
    }

    // MARK: - Parse Exchanges

    private func parseExchanges(fragments: [[String: Any]]?) -> [WordExchange] {
        var exchanges: [WordExchange] = []
        for fragment in fragments ?? [] {
            guard let text = fragment["text"] as? String else { continue }
            let components = text.components(separatedBy: "：")
            if components.count == 2 {
                exchanges.append(WordExchange(name: components[0], words: [components[1]]))
            }
        }
        return exchanges
    }
}

// MARK: - BingDictParsedData

private struct BingDictParsedData {
    var parts: [WordPart] = []
    var exchanges: [WordExchange] = []
    var simpleWords: [SimpleWordEntry] = []
    var phonetics: [WordPhonetic] = []
    var synonyms: [WordPart] = []
    var antonyms: [WordPart] = []
    var collocation: [WordPart] = []

    var entry: DictionaryEntry {
        DictionaryEntry(
            phonetics: phonetics.isEmpty ? nil : phonetics,
            parts: parts.isEmpty ? nil : parts,
            exchanges: exchanges.isEmpty ? nil : exchanges,
            simpleWords: simpleWords.isEmpty ? nil : simpleWords,
            synonyms: synonyms.isEmpty ? nil : synonyms,
            antonyms: antonyms.isEmpty ? nil : antonyms,
            collocation: collocation.isEmpty ? nil : collocation
        )
    }
}

// MARK: - Array Safe Subscript

extension Array {
    fileprivate subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
