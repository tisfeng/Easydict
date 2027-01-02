//
//  PluginResultMapper.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginResultMapper

/// Unidirectional mapper from the versioned public `PluginTranslateResult` protocol
/// into Easydict's internal `QueryResult` and `DictionaryEntry` models.
enum PluginResultMapper {
    // MARK: Internal

    /// Applies `pluginResult` onto `targetResult`, preserving plain `text` in `translatedResults`
    /// for copy/history and mapping any structured `dictionary` into `DictionaryEntry`.
    @discardableResult
    static func apply(
        _ pluginResult: PluginTranslateResult,
        queryText: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        into targetResult: QueryResult? = nil,
        networkPolicy: PluginNetworkPolicy = PluginNetworkPolicy(allowsNetwork: true),
        resolveLanguage: (String) -> TranslationLanguage = defaultLanguageResolver
    )
        -> QueryResult {
        let targetResult = targetResult ?? QueryResult()
        targetResult.queryText = queryText
        targetResult.from = from
        targetResult.to = to
        targetResult.error = nil

        if let detectedCode = pluginResult.detectedLanguage, !detectedCode.isEmpty {
            let detected = resolveLanguage(detectedCode)
            if detected != .auto {
                targetResult.from = detected
            }
        }

        // Always preserve plain `text` for copy/history even when structured dictionary data is present.
        targetResult.translatedResults = [pluginResult.text]

        if let dictionary = pluginResult.dictionary {
            targetResult.dictionaryEntry = mapDictionary(
                dictionary,
                queryText: queryText,
                defaultLanguage: targetResult.from,
                networkPolicy: networkPolicy,
                resolveLanguage: resolveLanguage
            )
        } else {
            targetResult.dictionaryEntry = nil
        }

        return targetResult
    }

    static func defaultLanguageResolver(_ code: String) -> TranslationLanguage {
        if code == "auto" { return .auto }
        return TranslationLanguage.language(fromCode: code)
    }

    /// Strips surrounding whitespace and leading/trailing `/` delimiters from phonetic text
    /// because Easydict's phonetic UI wraps values in `/.../` itself.
    static func normalizePhoneticValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    static func mapDictionary(
        _ dictionary: PluginDictionaryResult,
        queryText: String,
        defaultLanguage: TranslationLanguage,
        networkPolicy: PluginNetworkPolicy = PluginNetworkPolicy(allowsNetwork: true),
        resolveLanguage: (String) -> TranslationLanguage = defaultLanguageResolver
    )
        -> DictionaryEntry {
        let headword = (dictionary.word?.isEmpty == false ? dictionary.word : nil) ?? queryText

        let phonetics: [WordPhonetic]? = dictionary.phonetics.map { items in
            struct PhoneticDedupKey: Hashable {
                let word: String
                let language: TranslationLanguage
                let value: String?
                let accent: String?
            }

            var deduplicated: [WordPhonetic] = []
            var indexByKey: [PhoneticDedupKey: Int] = [:]

            for item in items {
                let phoneticValue = normalizePhoneticValue(item.text)
                let resolvedSpeakURL = sanitizeAudioURL(item.audioUrl, policy: networkPolicy)
                guard phoneticValue != nil || resolvedSpeakURL != nil else {
                    continue
                }

                let word = (item.word?.isEmpty == false ? item.word : nil) ?? headword
                let lang = item.language.map(resolveLanguage) ?? defaultLanguage
                let effectiveLang = lang == .auto ? defaultLanguage : lang
                let accent = item.accent?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedAccent = (accent?.isEmpty == false) ? accent : nil

                let key = PhoneticDedupKey(
                    word: word.lowercased(),
                    language: effectiveLang,
                    value: phoneticValue,
                    accent: resolvedAccent?.lowercased()
                )

                if let existingIndex = indexByKey[key] {
                    // Upgrade existing duplicate if it lacked audio and this entry provides one.
                    if deduplicated[existingIndex].speakURL == nil, let resolvedSpeakURL {
                        let existing = deduplicated[existingIndex]
                        deduplicated[existingIndex] = WordPhonetic(
                            word: existing.word,
                            language: existing.language,
                            value: existing.value,
                            speakURL: resolvedSpeakURL,
                            accent: existing.accent
                        )
                    }
                    continue
                }

                indexByKey[key] = deduplicated.count
                deduplicated.append(
                    WordPhonetic(
                        word: word,
                        language: effectiveLang,
                        value: phoneticValue,
                        speakURL: resolvedSpeakURL,
                        accent: resolvedAccent
                    )
                )
            }
            return deduplicated
        }

        var mappedParts: [WordPart] = []
        if let definitions = dictionary.definitions {
            for definition in definitions where !definition.meanings.isEmpty {
                mappedParts.append(WordPart(part: definition.partOfSpeech, means: definition.meanings))
            }
        }

        var mappedExchanges: [WordExchange] = []
        if let forms = dictionary.forms, !forms.isEmpty {
            // Preserve first-seen order while grouping multiple values under the same form name.
            var orderedNames: [String] = []
            var groupedValues: [String: [String]] = [:]
            for form in forms where !form.name.isEmpty && !form.value.isEmpty {
                if groupedValues[form.name] == nil {
                    orderedNames.append(form.name)
                }
                groupedValues[form.name, default: []].append(form.value)
            }
            for name in orderedNames {
                if let words = groupedValues[name], !words.isEmpty {
                    mappedExchanges.append(WordExchange(name: name, words: words))
                }
            }
        }

        let synonyms: [WordPart]? = dictionary.synonyms.flatMap { list in
            list.isEmpty ? nil : [WordPart(part: nil, means: list)]
        }
        let antonyms: [WordPart]? = dictionary.antonyms.flatMap { list in
            list.isEmpty ? nil : [WordPart(part: nil, means: list)]
        }

        return DictionaryEntry(
            phonetics: phonetics?.isEmpty == false ? phonetics : nil,
            parts: mappedParts.isEmpty ? nil : mappedParts,
            exchanges: mappedExchanges.isEmpty ? nil : mappedExchanges,
            tags: dictionary.tags?.isEmpty == false ? dictionary.tags : nil,
            etymology: dictionary.etymology,
            synonyms: synonyms,
            antonyms: antonyms
        )
    }

    // MARK: Private

    /// Only allows `https://` audio URLs when the plugin has network permission and does not target Easydict's server.
    private static func sanitizeAudioURL(_ raw: String?, policy: PluginNetworkPolicy) -> String? {
        guard policy.allowsNetwork,
              let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              (try? policy.validate(url: url, method: "GET")) != nil
        else {
            return nil
        }
        return trimmed
    }
}
