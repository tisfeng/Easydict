//
//  GoogleService+Translate.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - GoogleService + Translate

extension GoogleService {
    private func nonEnglishAudioURL(
        withText text: String,
        language: String,
        sign: String
    )
        -> String? {
        guard !isEnglishTTSLanguageCode(language) else { return nil }
        return getNonEnglishAudioURL(withText: text, language: language, sign: sign)
    }

    // MARK: - WebApp Translate

    /// The web app also returns dictionary and pronunciation data.
    func webAppTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        guard !text.isEmpty else {
            completion(result, QueryError(type: .parameter, message: "翻译的文本为空"))
            return
        }

        sendWebAppTranslate(text, from: from, to: to) { [weak self] responseObject, signText, _, error in
            guard let self, let result = result else {
                completion(QueryResult(), CancellationError())
                return
            }

            if let error = error {
                completion(result, error)
                return
            }

            if let responseArray = responseObject as? [Any] {
                let googleFromString = responseArray[2] as? String ?? ""
                let googleFrom = languageEnum(fromCode: googleFromString)
                let googleTo = to
                let googleFromAccent = googleFrom == .english ? englishTTSAccent() : nil

                result.raw = responseObject
                result.fromSpeakURL = nonEnglishAudioURL(
                    withText: text,
                    language: ttsLanguageCode(
                        for: googleFrom,
                        fallbackCode: googleFromString
                    ),
                    sign: signText ?? ""
                )

                var wordResult: DictionaryEntry?

                // 英文查词 中文查词
                if let phoneticArray = responseArray[0] as? [Any],
                   phoneticArray.count > 1,
                   let phonetics = phoneticArray[1] as? [Any],
                   phonetics.count > 3,
                   let phoneticText = phonetics[3] as? String {
                    wordResult = DictionaryEntry()

                    var phonetic = WordPhonetic(word: text, language: result.queryFromLanguage)
                    if googleFrom == .english {
                        let accent = googleFromAccent ?? englishTTSAccent()
                        phonetic.accent = accent
                        phonetic.name = accent == "uk"
                            ? String(
                                localized: "query.dictionary.uk_phonetic",
                                bundle: I18nHelper.shared.localizedBundle
                            )
                            : String(
                                localized: "query.dictionary.us_phonetic",
                                bundle: I18nHelper.shared.localizedBundle
                            )
                    } else {
                        phonetic.name = NSLocalizedString("query.dictionary.chinese_phonetic", comment: "")
                    }

                    phonetic.value = phoneticText
                    phonetic.speakURL = googleFrom == .english ? nil : result.fromSpeakURL
                    wordResult?.phonetics = [phonetic]
                }

                if let dictResult = responseArray[1] as? [[Any]] {
                    if wordResult == nil {
                        wordResult = DictionaryEntry()
                    }

                    if googleFrom == .english,
                       googleTo == .simplifiedChinese || googleTo == .traditionalChinese {
                        // 英文查词
                        var parts: [WordPart] = []
                        for obj in dictResult {
                            guard obj.count >= 2,
                                  let part = obj[0] as? String,
                                  let meanings = obj[1] as? [Any]
                            else { continue }

                            let partObj = WordPart(part: part, means: meanings.compactMap { $0 as? String })
                            if !partObj.means.isEmpty {
                                parts.append(partObj)
                            }
                        }
                        if !parts.isEmpty {
                            wordResult?.parts = parts
                        }
                    } else if googleFrom == .simplifiedChinese
                        || googleFrom == .traditionalChinese, googleTo == .english {
                        // 中文查词
                        var simpleWords: [SimpleWordEntry] = []
                        for obj in dictResult {
                            guard obj.count >= 3,
                                  let part = obj[0] as? String,
                                  let partWords = obj[2] as? [[Any]]
                            else { continue }

                            for wordObj in partWords {
                                guard wordObj.count >= 2,
                                      let wordStr = wordObj[0] as? String,
                                      let means = wordObj[1] as? [Any]
                                else { continue }

                                simpleWords.append(SimpleWordEntry(
                                    word: wordStr, part: part, means: means.compactMap { $0 as? String }
                                ))
                            }
                        }
                        if !simpleWords.isEmpty {
                            wordResult?.simpleWords = simpleWords
                        }
                    }
                }

                // Avoid displaying too long phonetic symbols.
                if wordResult?.parts != nil || wordResult?.simpleWords != nil || text.count <= 4 {
                    result.dictionaryEntry = wordResult
                }

                applyTranslation(from: responseArray, to: googleTo, result: result)

                if result.dictionaryEntry != nil || result.translatedResults != nil {
                    completion(result, nil)
                    return
                }
            }

            gtxTranslate(text, from: from, to: to, completion: completion)
        }
    }

    /// Applies the translated text and its audio URL from a WebApp response.
    private func applyTranslation(
        from responseArray: [Any],
        to language: TranslationLanguage,
        result: QueryResult
    ) {
        guard let normalArray = responseArray[0] as? [[Any]] else { return }

        let normalResults = normalArray.compactMap { obj -> String? in
            guard let first = obj.first as? String else { return nil }
            return first.trim()
        }.filter { !$0.isEmpty }

        guard !normalResults.isEmpty else { return }

        result.translatedResults = normalResults

        let mergedText = normalResults.joined(separator: "\n")
        let sign = signFunction.call(withArguments: [mergedText])?.toString() ?? ""
        result.toSpeakURL = nonEnglishAudioURL(
            withText: mergedText,
            language: ttsLanguageCode(
                for: language,
                fallbackCode: languageCode(for: language)
            ),
            sign: sign
        )
    }

    // MARK: - GTX Translation Processing

    func gtxTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        completion: @escaping (QueryResult, (any Error)?) -> ()
    ) {
        guard !text.isEmpty else {
            completion(result, QueryError(type: .parameter, message: "翻译的文本为空"))
            return
        }

        sendGTXTranslate(text, from: from, to: to) { [weak self] responseObject, signText, _, error in
            guard let self, let result = result else {
                completion(QueryResult(), CancellationError())
                return
            }

            if let error = error {
                completion(result, error)
                return
            }

            if let responseDict = responseObject as? [String: Any] {
                let googleFromString = responseDict["src"] as? String ?? ""
                let googleFrom = languageEnum(fromCode: googleFromString)

                let googleTo = to
                result.fromSpeakURL = nonEnglishAudioURL(
                    withText: text,
                    language: ttsLanguageCode(
                        for: googleFrom,
                        fallbackCode: googleFromString
                    ),
                    sign: signText ?? ""
                )

                // 普通释义
                if let sentences = responseDict["sentences"] as? [[String: Any]] {
                    var translationArray: [String] = []

                    // !!!: This Google API has its own paragraph, \n\n , we need to join and convert to text array.
                    for sentenceDict in sentences {
                        if let trans = sentenceDict["trans"] as? String {
                            translationArray.append(trans)
                        }
                    }

                    let translatedText = translationArray.joined()
                    result.translatedResults = translatedText.toParagraphs()

                    let signTo =
                        signFunction.call(withArguments: [translatedText])?.toString() ?? ""
                    result.toSpeakURL = nonEnglishAudioURL(
                        withText: translatedText,
                        language: ttsLanguageCode(
                            for: googleTo,
                            fallbackCode: languageCode(for: googleTo)
                        ),
                        sign: signTo
                    )
                }

                if result.dictionaryEntry != nil || result.translatedResults != nil {
                    completion(result, nil)
                    return
                }
            }
            completion(result, QueryError(type: .api, message: nil))
        }
    }

    // MARK: - Language Detection

    func webAppDetect(
        _ text: String,
        completion: @escaping (TranslationLanguage, Error?) -> ()
    ) {
        guard !text.isEmpty else {
            completion(.auto, QueryError(type: .parameter, message: "识别语言的文本为空"))
            return
        }

        // 截取一部分识别语言就行
        let queryString = text.trimToMaxLength(73)

        sendWebAppTranslate(queryString, from: .auto, to: .auto) { responseObject, _, _, error in
            if let error = error {
                completion(.auto, error)
                return
            }

            if let responseArray = responseObject as? [Any],
               responseArray.count > 2,
               let googleFromString = responseArray[2] as? String {
                let googleFromLanguage = self.languageEnum(fromCode: googleFromString)

                /**
                 Sometimes, scr is different from extended_srclangs, such as "開門 ": src = "zh-CN", extended_srclangs = "zh-TW"
                 */
                if responseArray.count > 8,
                   let languageArray = responseArray[8] as? [Any],
                   let languages = languageArray.last as? [Any],
                   let language = languages.first as? String {
                    logInfo("Google detect language: \(language)")
                    if let lang = self.language(fromCode: language), lang != .auto {
                        completion(lang, nil)
                        return
                    }
                }
                completion(googleFromLanguage, nil)
                return
            }
            completion(.auto, QueryError(type: .api, message: "识别语言失败"))
        }
    }
}
