//
//  OfflineSpeechTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/31.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import os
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

    @Test("Native rate changes the duration of the same bilingual sentence")
    func speechRate() async throws {
        func frames(_ rate: Float) async throws -> Int {
            let counter = OSAllocatedUnfairLock(initialState: 0)
            try await OfflineSpeech.shared.synthesize("今天用 Easydict 查单词。", voice: .suqing, rate: rate) { samples in
                counter.withLock { $0 += samples.count }
            }
            return counter.withLock { $0 }
        }
        let slow = try await frames(0.6)
        let normal = try await frames(1)
        let fast = try await frames(1.6)
        #expect(slow > normal && normal > fast && fast > 0)
    }

    @Test("Bundled bilingual weights produce finite audible samples with every voice")
    func bilingual() async throws {
        for voice in MiliVoice.allCases {
            try await OfflineSpeech.shared.synthesize("你好，Apple。", voice: voice, rate: 1) { samples in
                #expect(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
                #expect(samples.contains { abs($0) > 0.01 })
            }
        }
    }
}
