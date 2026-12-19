//
//  LanguageMetadata.swift
//  Easydict
//
//  Created by tisfeng on 2022/12/1.
//  Copyright © 2022 izual. All rights reserved.
//

import Foundation

/// The display order also determines precedence when language codes overlap.
struct LanguageMetadata {
    // MARK: Lifecycle

    init(
        _ language: Language,
        _ chineseName: String,
        _ nativeName: String,
        _ flag: String,
        _ code: String,
        _ voice: String
    ) {
        self.language = language
        self.chineseName = chineseName
        self.nativeName = nativeName
        self.flagEmoji = flag
        self.code = code
        self.voiceLocaleIdentifier = voice
    }

    // MARK: Internal

    static let ordered: [Self] = [
        .init(.auto, "自动检测", "auto", "🌐", "und", ""),
        .init(.simplifiedChinese, "简体中文", "简体中文", "🇨🇳", "zh-Hans", "zh_CN"),
        .init(.traditionalChinese, "繁体中文", "繁體中文", "🇭🇰", "zh-Hant", "zh_TW"),
        .init(.classicalChinese, "文言文", "文言文", "📜", "lzh", "zh_CN"),
        .init(.english, "英语", "English", "🇬🇧", "en", "en_US"),
        .init(.japanese, "日语", "日本語", "🇯🇵", "ja", "ja_JP"),
        .init(.korean, "韩语", "한국어", "🇰🇷", "ko", "ko_KR"),
        .init(.french, "法语", "Français", "🇫🇷", "fr", "fr_FR"),
        .init(.spanish, "西班牙语", "Español", "🇪🇸", "es", "es_ES"),
        .init(.catalan, "加泰罗尼亚语", "Català", "🇪🇸", "ca", "ca_ES"),
        .init(.portuguese, "葡萄牙语", "Português", "🇵🇹", "pt", "pt_PT"),
        .init(.brazilianPortuguese, "葡萄牙语（巴西）", "Português (Brasil)", "🇧🇷", "pt-BR", "pt_BR"),
        .init(.italian, "意大利语", "Italiano", "🇮🇹", "it", "it_IT"),
        .init(.german, "德语", "Deutsch", "🇩🇪", "de", "de_DE"),
        .init(.russian, "俄语", "Русский", "🇷🇺", "ru", "ru_RU"),
        .init(.arabic, "阿拉伯语", "العربية", "🇸🇦", "ar", "ar_AE"),
        .init(.swedish, "瑞典语", "Svenska", "🇸🇪", "sv", "sv_SE"),
        .init(.romanian, "罗马尼亚语", "Română", "🇷🇴", "ro", "ro_RO"),
        .init(.thai, "泰语", "ไทย", "🇹🇭", "th", "th_TH"),
        .init(.slovak, "斯洛伐克语", "Slovenčina", "🇸🇰", "sk", "sk_SK"),
        .init(.dutch, "荷兰语", "Nederlands", "🇳🇱", "nl", "nl_NL"),
        .init(.hungarian, "匈牙利语", "Magyar", "🇭🇺", "hu", "hu_HU"),
        .init(.greek, "希腊语", "Ελληνικά", "🇬🇷", "el", "el_GR"),
        .init(.danish, "丹麦语", "Dansk", "🇩🇰", "da", "da_DK"),
        .init(.finnish, "芬兰语", "Suomi", "🇫🇮", "fi", "fi_FI"),
        .init(.polish, "波兰语", "Polski", "🇵🇱", "pl", "pl_PL"),
        .init(.czech, "捷克语", "Čeština", "🇨🇿", "cs", "cs_CZ"),
        .init(.turkish, "土耳其语", "Türkçe", "🇹🇷", "tr", "tr_TR"),
        .init(.lithuanian, "立陶宛语", "Lietuvių", "🇱🇹", "lt", "lt_LT"),
        .init(.latvian, "拉脱维亚语", "Latviešu", "🇱🇻", "lv", "lv_LV"),
        .init(.ukrainian, "乌克兰语", "Українська", "🇺🇦", "uk", "uk_UA"),
        .init(.bulgarian, "保加利亚语", "Български", "🇧🇬", "bg", "bg_BG"),
        .init(.indonesian, "印尼语", "Bahasa Indonesia", "🇮🇩", "id", "id_ID"),
        .init(.malay, "马来语", "Bahasa Melayu", "🇲🇾", "ms", "ms_MY"),
        .init(.slovenian, "斯洛文尼亚语", "Slovenščina", "🇸🇮", "sl", "sl_SI"),
        .init(.estonian, "爱沙尼亚语", "Eesti", "🇪🇪", "et", "et_EE"),
        .init(.vietnamese, "越南语", "Tiếng Việt", "🇻🇳", "vi", "vi_VN"),
        .init(.persian, "波斯语", "فارسی", "🇮🇷", "fa", "fa_IR"),
        .init(.hindi, "印地语", "हिन्दी", "🇮🇳", "hi", "hi_IN"),
        .init(.telugu, "泰卢固语", "తెలుగు", "🇮🇳", "te", "te_IN"),
        .init(.tamil, "泰米尔语", "தமிழ்", "🇮🇳", "ta", "ta_IN"),
        .init(.urdu, "乌尔都语", "اردو", "🇮🇳", "ur", "ur_PK"),
        .init(.filipino, "菲律宾语", "Filipino", "🇵🇭", "fil", "fil_PH"),
        .init(.khmer, "高棉语", "ភាសាខ្មែរ", "🇰🇭", "km", "km_KH"),
        .init(.lao, "老挝语", "ພາສາລາວ", "🇱🇦", "lo", "lo_LA"),
        .init(.bengali, "孟加拉语", "বাংলা", "🇧🇩", "bn", "bn_BD"),
        .init(.burmese, "缅甸语", "ဗမာစာ", "🇲🇲", "my", "my_MM"),
        .init(.norwegian, "挪威语", "Norsk", "🇳🇴", "nb", "nb_NO"),
        .init(.serbian, "塞尔维亚语", "Српски", "🇷🇸", "sr-Cyrl", "sr_Cyrl"),
        .init(.croatian, "克罗地亚语", "Hrvatski", "🇭🇷", "hr", "hr_HR"),
        .init(.mongolian, "蒙古语", "Монгол", "🇲🇳", "mn-Mong", "mn_MN"),
        .init(.hebrew, "希伯来语", "עברית", "🇮🇱", "he", "he_IL"),
        .init(.georgian, "格鲁吉亚语", "ქართული", "🇬🇪", "ka", "ka_GE"),
        .init(.uyghur, "维吾尔语", "ئۇيغۇرچە", "🇨🇳", "ug", "ug_CN"),
    ]

    static let byLanguage = Dictionary(uniqueKeysWithValues: ordered.map { ($0.language, $0) })

    let language: Language
    let chineseName: String
    let nativeName: String
    let flagEmoji: String
    let code: String
    let voiceLocaleIdentifier: String
}
