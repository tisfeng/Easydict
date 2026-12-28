//
//  YoudaoService+Dict.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/2.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import Foundation

extension YoudaoService {
    func queryDictionaryV4(
        text: String,
        from: TranslationLanguage,
        to: TranslationLanguage
    ) async throws
        -> YoudaoDictResponseV4 {
        guard supportedQueryType().contains(.dictionary) else {
            throw QueryError(type: .unsupportedQueryType)
        }

        guard let foreignLanguage = dictionaryLanguage(from: from, to: to) else {
            throw QueryError(type: .unsupportedLanguage)
        }

        let parameters = Self.webDictParameters(text: text, foreignLanguage: foreignLanguage)
        let url = "\(kYoudaoDictURL)/jsonapi_s?doctype=json&jsonversion=4"

        do {
            // Get the raw data
            let responseData = try await AF.request(
                url,
                method: .post,
                parameters: parameters
            )
            .serializingData()
            .value

            // Decode the data
            return try JSONDecoder().decode(YoudaoDictResponseV4.self, from: responseData)
        } catch {
            throw QueryError(
                type: .api,
                message: "Failed to query Youdao dictionary: \(error)"
            )
        }
    }

    /// Share signed web dictionary parameters with word suggestions.
    static func webDictParameters(text: String, foreignLanguage: String) -> [String: Any] {
        let ww = "\(text)webdict"
        let time = ww.count % 10
        let salt = ww.md5()
        let key = "Mk6hqtUp33DGGtoS63tTJbMUYjRrG1Lu"
        let sign = "web\(text)\(time)\(key)\(salt)".md5()

        return [
            "q": text,
            "le": foreignLanguage,
            "client": "web",
            "t": time,
            "sign": sign,
            "keyfrom": "webdict",
        ] as [String: Any]
    }

    /// Validation and HTTP requests can supply a pair without filling the window's query model.
    func dictionaryLanguage(from: TranslationLanguage, to: TranslationLanguage) -> String? {
        let foreign = from.isChinese ? to : from
        guard from.isChinese || to.isChinese,
              [TranslationLanguage.english, .japanese, .french, .korean].contains(foreign)
        else { return nil }
        return languageCode(forLanguage: foreign)
    }
}
