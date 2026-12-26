//
//  Defaults+ServiceKeys.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults

private let EZDeepLTranslationAPIKey = "EZDeepLTranslationAPIKey"

// Service Configuration
extension Defaults.Keys {
    static let customOpenAINameNumbers = Key<[String: Int]>("EZCustomOpenAINameNumbers", default: [:])

    // DeepL
    static let deepLAuth = Key<String>("EZDeepLAuthKey", default: "")
    static let deepLWebAppVersionCache = Key<String>(
        "EZDeepLWebAppVersionCacheKey",
        default: ""
    )
    static let deepLTranslation = Key<DeepLAPIUsagePriority>(
        EZDeepLTranslationAPIKey,
        default: DeepLAPIUsagePriority.webFirst
    )
    static let deepLTranslateEndPointKey = Key<String>("EZDeepLTranslateEndPointKey", default: "")

    // Bing
    static let bingCookieKey = Key<String>("EZBingCookieKey", default: "")

    // niu
    static let niuTransAPIKey = Key<String>("EZNiuTransAPIKey", default: "")

    // Caiyun
    static let caiyunToken = Key<String>("EZCaiyunToken", default: "")

    // Ali
    static let aliAccessKeyId = Key<String>("EZAliAccessKeyId", default: "")
    static let aliAccessKeySecret = Key<String>("EZAliAccessKeySecret", default: "")
    static let aliServiceApiTypeKey = Key<ServiceAPIType>(
        "EZAliServiceApiTypeKey", default: .secretKey
    )

    // baidu
    static let baiduAppId = Key<String>("EZBaiduAppId", default: "")
    static let baiduSecretKey = Key<String>("EZBaiduSecretKey", default: "")
    static let baiduServiceApiTypeKey = Key<ServiceAPIType>(
        "EZBaiduServiceApiTypeKey", default: .secretKey
    )

    // Volcano
    static let volcanoAccessKeyID = Key<String>("EZVolcanoAccessKeyID", default: "")
    static let volcanoSecretAccessKey = Key<String>("EZVolcanoSecretAccessKey", default: "")

    // Doubao
    static let doubaoAPIKey = Key<String>("EZDoubaoAPIKey", default: "")
    static let doubaoModel = Key<String>("EZDoubaoModelKey", default: DoubaoService.defaultModelIdentifier)
}
