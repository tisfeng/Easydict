//
//  BingClient.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import Foundation

private let kAudioMIMEType = "audio/mpeg"

// MARK: - BingTranslateCompletion

typealias BingTranslateCompletion = (
    _ translateData: Data?,
    _ lookupData: Data?,
    _ translateError: Error?,
    _ lookupError: Error?
)
    -> ()

// MARK: - BingClient

class BingClient {
    // MARK: Lifecycle

    init(session: Session = .default) {
        self.requests = BingRequestTracker(session: session)
        self.bingConfig = BingConfig.loadFromUserDefaults()
    }

    // MARK: Internal

    // MARK: - Public Properties

    private(set) var bingConfig: BingConfig

    // MARK: - Public Methods

    func translateText(
        text: String,
        from: String,
        to: String,
        completionHandler completion: @escaping BingTranslateCompletion
    ) {
        let context = TranslationContext(completion: completion)
        requests.begin(context.id)

        startTranslation(text: text, from: from, to: to, context: context, canRetryFetchHost: true)
    }

    func fetchTextToAudio(
        text: String,
        fromLanguage from: TranslationLanguage,
        accent: String?,
        requestID: UUID? = nil,
        completion: @escaping (Data?, Error?) -> ()
    ) {
        let isNewRequest = requestID == nil
        let requestID = requestID ?? requests.begin()
        if isNewRequest {
            // Translation may have refreshed the persisted host or token since the last speech request.
            bingConfig = BingConfig.loadFromUserDefaults()
        }
        fetchBingHost(requestID: requestID, callback: { [weak self] in
            guard let self = self else {
                completion(nil, CancellationError())
                return
            }

            fetchBingConfig(requestID: requestID) { [weak self] in
                guard let self = self else {
                    completion(nil, CancellationError())
                    return
                }

                let ssml = BingSpeech.ssml(text: text, language: from, accent: accent)
                let parameters: [String: Any] = [
                    "ssml": ssml,
                    "token": bingConfig.token ?? "",
                    "key": bingConfig.key ?? "",
                ]

                guard let request = requests.request(
                    url: bingConfig.tfetttsURLString,
                    method: .post,
                    parameters: parameters,
                    headers: requestHeaders(includeCookie: true),
                    requestID: requestID
                ) else {
                    completion(nil, CancellationError())
                    return
                }
                request.responseData { [weak self] response in
                    guard let self = self else {
                        completion(nil, CancellationError())
                        return
                    }
                    requests.untrack(request)
                    guard requests.isCurrent(requestID) else {
                        completion(nil, CancellationError())
                        return
                    }

                    if let error = response.error {
                        if isCancelledError(error) {
                            completion(nil, CancellationError())
                            return
                        }
                        completion(nil, error)
                        return
                    }

                    let audioData = response.data
                    if response.response?.mimeType == kAudioMIMEType {
                        completion(audioData, nil)
                        return
                    }

                    // If host has changed, use new host to fetch again.
                    if let host = response.response?.url?.host, bingConfig.host != host {
                        logInfo("bing host changed: \(host)")
                        bingConfig.host = host
                        bingConfig.saveToUserDefaults()

                        fetchTextToAudio(
                            text: text, fromLanguage: from, accent: accent,
                            requestID: requestID, completion: completion
                        )
                    } else {
                        completion(nil, nil)
                    }
                }
            } failure: { error in
                completion(nil, error)
            }
        }, failure: { error in
            completion(nil, error)
        })
    }

    func translateTextFromDict(
        text: String,
        completion: @escaping ([String: Any]?, Error?) -> ()
    ) {
        let requestID = requests.begin()
        fetchBingHost(requestID: requestID, callback: { [weak self] in
            guard let self = self else {
                completion(nil, CancellationError())
                return
            }

            guard let request = requests.request(
                url: bingConfig.dictTranslateURLString,
                method: .get,
                parameters: ["q": text],
                headers: requestHeaders(includeCookie: true),
                requestID: requestID
            ) else {
                completion(nil, CancellationError())
                return
            }
            request.responseData { [weak self] response in
                guard let self = self else {
                    completion(nil, CancellationError())
                    return
                }
                requests.untrack(request)
                guard requests.isCurrent(requestID) else {
                    completion(nil, CancellationError())
                    return
                }

                if let error = response.error {
                    if isCancelledError(error) {
                        completion(nil, CancellationError())
                        return
                    }
                    completion(nil, error)
                    return
                }

                guard let data = response.data,
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    completion(nil, QueryError(type: .api, message: "bing dict translate json parse fail"))
                    return
                }

                completion(dict, nil)
            }
        }, failure: { error in
            completion(nil, error)
        })
    }

    func reset() {
        cancelActiveRequests()
        bingConfig.resetToken()
    }

    func cancelActiveRequests() {
        requests.cancelAll()
    }

    // MARK: Private

    private let requests: BingRequestTracker
}

// MARK: - BingClient Translation

extension BingClient {
    // Responses arrive on the main queue; each query owns its completion.
    private final class TranslationContext {
        // MARK: Lifecycle

        init(completion: @escaping BingTranslateCompletion) {
            self.completion = completion
        }

        // MARK: Internal

        let id = UUID()
        var translateData: Data?
        var lookupData: Data?
        var translateError: Error?
        var lookupError: Error?
        var responseCount = 0

        func finish(_ translateData: Data?, _ lookupData: Data?, _ translateError: Error?, _ lookupError: Error?) {
            completionLock.lock()
            let callback = completion
            completion = nil
            completionLock.unlock()
            callback?(translateData, lookupData, translateError, lookupError)
        }

        func resetResponses() {
            translateData = nil
            lookupData = nil
            translateError = nil
            lookupError = nil
            responseCount = 0
        }

        // MARK: Private

        private let completionLock = NSLock()
        private var completion: BingTranslateCompletion?
    }

    private func startTranslation(
        text: String,
        from: String,
        to: String,
        context: TranslationContext,
        canRetryFetchHost: Bool
    ) {
        let completion: BingTranslateCompletion =
            { [weak self] translateData, lookupData, translateError, lookupError in
                guard let self, requests.isCurrent(context.id) else {
                    context.finish(nil, nil, CancellationError(), nil)
                    return
                }
                context.finish(translateData, lookupData, translateError, lookupError)
            }
        let executeCallback = { [weak self] in
            guard let self else {
                completion(nil, nil, CancellationError(), nil)
                return
            }
            context.responseCount += 1
            guard context.responseCount == 2 else { return }
            guard requests.isCurrent(context.id) else {
                completion(nil, nil, CancellationError(), nil)
                return
            }

            // An empty response pair can indicate a stale host after a network change.
            if canRetryFetchHost,
               context.translateData?.isEmpty == true,
               context.lookupData?.isEmpty == true {
                bingConfig.resetToken()
                bingConfig.host = nil
                bingConfig.saveToUserDefaults()
                context.resetResponses()
                startTranslation(text: text, from: from, to: to, context: context, canRetryFetchHost: false)
                return
            }
            completion(context.translateData, context.lookupData, context.translateError, context.lookupError)
        }

        let requestID = context.id
        fetchBingHost(requestID: requestID, callback: { [weak self] in
            guard let self = self else {
                completion(nil, nil, CancellationError(), nil)
                return
            }

            guard requests.isCurrent(context.id) else {
                completion(nil, nil, CancellationError(), nil)
                return
            }

            fetchBingConfig(requestID: requestID) { [weak self] in
                guard let self = self else {
                    completion(nil, nil, CancellationError(), nil)
                    return
                }

                guard requests.isCurrent(context.id) else {
                    completion(nil, nil, CancellationError(), nil)
                    return
                }

                let parameters: [String: Any] = [
                    "text": text,
                    "to": to,
                    "token": bingConfig.token ?? "",
                    "key": bingConfig.key ?? "",
                ]

                // Get translate data
                var translateParameters = parameters
                translateParameters["fromLang"] = from
                translateParameters["tryFetchingGenderDebiasedTranslations"] = "true"

                guard sendTranslateRequest(
                    parameters: translateParameters,
                    context: context,
                    completion: completion,
                    didRespond: executeCallback
                ) else { return }

                var dictParameters = parameters
                dictParameters["from"] = from
                sendLookupRequest(
                    parameters: dictParameters,
                    context: context,
                    completion: completion,
                    didRespond: executeCallback
                )
            } failure: { error in
                completion(nil, nil, error, nil)
            }
        }, failure: { error in
            completion(nil, nil, error, nil)
        })
    }

    private func sendTranslateRequest(
        parameters: Parameters,
        context: TranslationContext,
        completion: @escaping BingTranslateCompletion,
        didRespond: @escaping () -> ()
    )
        -> Bool {
        guard let translateRequest = requests.request(
            url: bingConfig.ttranslatev3URLString,
            method: .post,
            parameters: parameters,
            headers: requestHeaders(includeCookie: true),
            requestID: context.id
        ) else {
            completion(nil, nil, CancellationError(), nil)
            return false
        }
        translateRequest.responseData { [weak self] response in
            guard let self = self else {
                completion(nil, nil, CancellationError(), nil)
                return
            }
            requests.untrack(translateRequest)

            if let error = response.error {
                if isCancelledError(error) {
                    context.translateError = CancellationError()
                    didRespond()
                    return
                }

                // if this problem occurs, you can try switching networks
                // if you use a VPN, you can try replacing nodes，or try adding `bing.com` into a direct rule
                // https://immersivetranslate.com/docs/faq/#429-%E9%94%99%E8%AF%AF
                if response.response?.statusCode == 429 {
                    context.translateError = QueryError(
                        type: .api,
                        message: "429 error, Bing translate too many requests"
                    )
                } else {
                    context.translateError = error
                }
                didRespond()
                return
            }

            guard let data = response.data else {
                context.translateError = QueryError(
                    type: .api,
                    message: "bing translate responseObject is not Data"
                )
                didRespond()
                return
            }

            context.translateData = data
            didRespond()
        }
        return true
    }

    private func sendLookupRequest(
        parameters: Parameters,
        context: TranslationContext,
        completion: @escaping BingTranslateCompletion,
        didRespond: @escaping () -> ()
    ) {
        guard let lookupRequest = requests.request(
            url: bingConfig.tlookupv3URLString,
            method: .post,
            parameters: parameters,
            headers: requestHeaders(includeCookie: true),
            requestID: context.id
        ) else {
            completion(nil, nil, CancellationError(), nil)
            return
        }
        lookupRequest.responseData { [weak self] response in
            guard let self = self else {
                completion(nil, nil, CancellationError(), nil)
                return
            }
            requests.untrack(lookupRequest)

            if let error = response.error {
                if isCancelledError(error) {
                    context.lookupError = CancellationError()
                    didRespond()
                    return
                }

                logError("bing lookup error: \(error)")
                context.lookupError = error
                didRespond()
                return
            }

            guard let data = response.data else {
                context.lookupError = QueryError(type: .api, message: "bing lookup responseObject is not Data")
                didRespond()
                return
            }

            context.lookupData = data
            didRespond()
        }
    }
}

// MARK: - BingClient Configuration

extension BingClient {
    private func fetchBingHost(requestID: UUID, callback: @escaping () -> (), failure: @escaping (Error) -> ()) {
        guard requests.isCurrent(requestID) else {
            failure(CancellationError())
            return
        }
        if bingConfig.host != nil {
            callback()
            return
        }

        // For www.bing.com, sometimes it won't return redirect URL, so we use cn.bing.com
        let webBingURLString = "http://\(BingConfig.chinaHost)"

        guard let request = requests.request(
            url: webBingURLString, method: .get, headers: requestHeaders(includeCookie: true), requestID: requestID
        ) else {
            failure(CancellationError())
            return
        }
        request.responseData { [weak self] response in
            guard let self = self else {
                failure(CancellationError())
                return
            }
            requests.untrack(request)
            guard requests.isCurrent(requestID) else {
                failure(CancellationError())
                return
            }

            if let error = response.error {
                if isCancelledError(error) {
                    failure(CancellationError())
                    return
                }

                bingConfig.host = BingConfig.chinaHost
                bingConfig.saveToUserDefaults()
                callback()
                return
            }

            let host = response.response?.url?.host ?? BingConfig.chinaHost
            bingConfig.host = host
            bingConfig.saveToUserDefaults()
            logInfo("bing host: \(host)")
            callback()
        }
    }

    private func fetchBingConfig(requestID: UUID, callback: @escaping () -> (), failure: @escaping (Error) -> ()) {
        guard requests.isCurrent(requestID) else {
            failure(CancellationError())
            return
        }
        if !bingConfig.isBingTokenExpired() {
            callback()
            return
        }

        let url = bingConfig.translatorURLString
        guard let request = requests.request(url: url, method: .get, headers: requestHeaders(), requestID: requestID)
        else {
            failure(CancellationError())
            return
        }
        request.responseData { [weak self] response in
            guard let self = self else {
                failure(CancellationError())
                return
            }
            requests.untrack(request)
            guard requests.isCurrent(requestID) else {
                failure(CancellationError())
                return
            }

            if let error = response.error {
                if isCancelledError(error) {
                    failure(CancellationError())
                    return
                }
                failure(error)
                return
            }

            guard let data = response.data else {
                let error = QueryError(type: .api, message: "bing htmlSession responseObject is not Data")
                failure(error)
                return
            }

            guard let responseString = String(data: data, encoding: .utf8) else {
                let error = QueryError(type: .api, message: "bing html response string is nil")
                failure(error)
                return
            }

            guard let ig = BingConfigParser.getIGValue(from: responseString), !ig.isEmpty else {
                let error = QueryError(type: .api, message: "bing IG is empty")
                failure(error)
                return
            }
            logInfo("bing IG: \(ig)")

            guard let iid = BingConfigParser.getDataIidValue(from: responseString), !iid.isEmpty else {
                let error = QueryError(type: .api, message: "bing IID is empty")
                failure(error)
                return
            }
            logInfo("bing IID: \(iid)")

            guard let arr = BingConfigParser.getParamsAbusePreventionHelperArray(from: responseString),
                  arr.count == 3 else {
                let error = QueryError(type: .api, message: "bing get key and token failed")
                failure(error)
                return
            }

            let key = arr[0]
            guard !key.isEmpty else {
                let error = QueryError(type: .api, message: "bing key is empty")
                failure(error)
                return
            }

            let token = arr[1]
            guard !token.isEmpty else {
                let error = QueryError(type: .api, message: "bing token is empty")
                failure(error)
                return
            }
            logInfo("bing key: \(key)")
            logInfo("bing token: \(token)")

            let expirationInterval = arr[2]

            bingConfig.IG = ig
            bingConfig.IID = iid
            bingConfig.key = key
            bingConfig.token = token
            bingConfig.expirationInterval = expirationInterval
            bingConfig.saveToUserDefaults()
            callback()
        }
    }
}

// MARK: - BingClient Request Management

extension BingClient {
    private func requestHeaders(includeCookie: Bool = false) -> HTTPHeaders {
        var headers = HTTPHeaders([
            "User-Agent": AppConstants.userAgent,
        ])

        if includeCookie, !bingConfig.cookie.isEmpty {
            headers.add(name: "Cookie", value: bingConfig.cookie)
        }

        return headers
    }

    private func isCancelledError(_ error: Error) -> Bool {
        if let error = error as? AFError {
            return error.isExplicitlyCancelledError || error.underlyingError.map(isCancelledError) == true
        }
        return error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
