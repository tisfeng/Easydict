//
//  GoogleService+Requests.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import Foundation

private let kGoogleUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/77.0.3865.120 Safari/537.36"

extension GoogleService {
    // MARK: - WebApp Network Request

    func sendWebAppTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        completion: @escaping (Any?, String?, NSMutableDictionary?, Error?) -> ()
    ) {
        let sign = signFunction.call(withArguments: [text])?.toString() ?? ""

        var url = "\(defaultTranslateURL)/translate_a/single"
        url += "?dt=at&dt=bd&dt=ex&dt=ld&dt=md&dt=qca&dt=rw&dt=rm&dt=ss&dt=t"

        let sourceLangCode = languageCode(for: from) ?? ""
        let targetLangCode = languageCode(for: to) ?? ""

        let params: [String: Any] = [
            "client": "webapp",
            "sl": sourceLangCode,
            "tl": targetLangCode,
            "hl": "en", // zh-CN, en
            "otf": "2",
            "ssel": "3",
            "tsel": "0",
            "kc": "6",
            "tk": sign,
            "q": text,
        ]

        sendTranslationRequest(url: url, parameters: params, sign: sign, completion: completion)
    }

    // MARK: - GTX Translate

    /// GTX can only get translation and src language.
    func sendGTXTranslate(
        _ text: String,
        from: TranslationLanguage,
        to: TranslationLanguage,
        completion: @escaping (Any?, String?, NSMutableDictionary?, Error?) -> ()
    ) {
        let sign = signFunction.call(withArguments: [text])?.toString() ?? ""
        let url = "\(defaultTranslateURL)/translate_a/single"

        let fromLanguage = languageCode(for: from) ?? ""
        let toLanguage = languageCode(for: to) ?? ""

        let params: [String: Any] = [
            "q": text,
            "sl": fromLanguage,
            "tl": toLanguage,
            "dt": "t",
            "dj": "1",
            "ie": "UTF-8",
            "client": "gtx",
        ]

        sendTranslationRequest(url: url, parameters: params, sign: sign, completion: completion)
    }

    // MARK: - TKK Management

    func sendGetWebAppTKKRequest(completion: @escaping (String?, Error?) -> ()) {
        let url = defaultTranslateURL

        googleRequest(url: url).responseData { [weak self] response in
            guard let self = self else {
                completion(nil, CancellationError())
                return
            }

            if let error = response.error {
                if (error as NSError).code == NSURLErrorCancelled {
                    completion(nil, CancellationError())
                    return
                }
                completion(nil, QueryError(type: .api, message: "谷歌翻译获取 tkk 失败"))
                return
            }

            var tkkResult: String?
            if let data = response.data,
               let string = String(data: data, encoding: .utf8) {
                // tkk:'437961.2280157552'
                let pattern = "tkk:'\\d+\\.\\d+',"
                let regex = try? NSRegularExpression(
                    pattern: pattern, options: .caseInsensitive
                )
                let matches =
                    regex?.matches(
                        in: string,
                        options: .reportCompletion,
                        range: NSRange(location: 0, length: string.count)
                    ) ?? []

                for match in matches {
                    let tkk = (string as NSString).substring(with: match.range)
                    if tkk.count > 7 {
                        tkkResult = (tkk as NSString).substring(
                            with: NSRange(location: 5, length: tkk.count - 7)
                        )
                        break
                    }
                }
            }

            if let tkk = tkkResult, !tkk.isEmpty {
                completion(tkk, nil)
            } else if let tkk = windowObject.objectForKeyedSubscript("TKK").toString(),
                      !tkk.isEmpty {
                completion(tkk, nil)
            } else {
                completion(nil, QueryError(type: .api, message: "谷歌翻译获取 tkk 失败"))
            }
        }
    }

    func updateWebAppTKK(completion: @escaping (Error?) -> ()) {
        let now = Int64(Date().timeIntervalSince1970) / 3600
        if let tkk = windowObject.objectForKeyedSubscript("TKK").toString(),
           let firstComponent = tkk.components(separatedBy: ".").first,
           let tkkTime = Int64(firstComponent),
           tkkTime == now {
            completion(nil)
            return
        }

        sendGetWebAppTKKRequest { [weak self] tkk, error in
            guard let self = self else {
                completion(CancellationError())
                return
            }
            if let tkk = tkk {
                windowObject.setObject(
                    tkk, forKeyedSubscript: "TKK" as NSCopying & NSObjectProtocol
                )
                completion(nil)
            } else {
                completion(error)
            }
        }
    }

    /// Update the web app TKK value using async/await.
    func updateWebAppTKK() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(), Error>) in
            updateWebAppTKK { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private func sendTranslationRequest(
        url: String,
        parameters: Parameters,
        sign: String,
        completion: @escaping (Any?, String?, NSMutableDictionary?, Error?) -> ()
    ) {
        let request = googleRequest(url: url, parameters: parameters)
        queryModel.setStop(
            {
                request.cancel()
            }, serviceType: serviceType().rawValue
        )

        request.responseData { [weak self] response in
            guard let self = self else {
                completion(nil, nil, nil, CancellationError())
                return
            }
            if queryModel.isServiceStopped(serviceType().rawValue) == true {
                completion(nil, nil, nil, CancellationError())
                return
            }

            if let error = response.error {
                if (error as NSError).code == NSURLErrorCancelled {
                    completion(nil, nil, nil, CancellationError())
                    return
                }
                completion(nil, nil, nil, QueryError(type: .api, message: nil))
                return
            }

            guard let data = response.data else {
                completion(nil, nil, nil, QueryError(type: .api, message: nil))
                return
            }

            do {
                let responseObject = try JSONSerialization.jsonObject(with: data)
                completion(responseObject, sign, nil, nil)
            } catch {
                completion(nil, nil, nil, QueryError(type: .api, message: nil))
            }
        }
    }

    @discardableResult
    private func googleRequest(
        url: String,
        parameters: Parameters? = nil
    )
        -> DataRequest {
        AF.request(
            url,
            method: .get,
            parameters: parameters,
            headers: HTTPHeaders([
                "User-Agent": kGoogleUserAgent,
            ]),
            requestModifier: { request in
                request.timeoutInterval = AppConstants.networkTimeoutInterval
            }
        )
        .validate(statusCode: 200 ..< 300)
    }
}
