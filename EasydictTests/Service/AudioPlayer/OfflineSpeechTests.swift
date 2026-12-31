//
//  OfflineSpeechTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/31.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("Offline speech", .tags(.unit))
struct OfflineSpeechTests {
    @Test("Explicit accents take precedence over the preferred English accent")
    func routing() {
        func matches(_ language: TranslationLanguage, _ accent: String?, british: Bool = false) -> Bool {
            Pronunciation(text: "Apple", language: language, accent: accent).supportsOffline(preferBritish: british)
        }
        #expect(matches(.english, "us", british: true))
        #expect(!matches(.english, "uk"))
        #expect(!matches(.english, nil, british: true))
        #expect(matches(.traditionalChinese, "uk"))
        #expect(!matches(.japanese, nil))
        #expect(!matches(.auto, nil))
    }

    @Test("Bundled bilingual weights produce finite audible samples with every voice")
    func bilingual() async throws {
        for voice in MiliVoice.allCases {
            try await OfflineSpeech.shared.synthesize("你好，Apple。", voice: voice) { samples in
                #expect(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
                #expect(samples.contains { abs($0) > 0.01 })
            }
        }
    }
}
