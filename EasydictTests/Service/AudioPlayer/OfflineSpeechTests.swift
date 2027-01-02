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

    @Test("Word overrides take priority without changing sentence, accent or explicit service routing")
    func playbackOrder() {
        let word = Pronunciation(text: "apple", language: .english, accent: "us")
        let british = Pronunciation(text: "apple", language: .english, accent: "uk")
        let sentence = Pronunciation(text: "Good morning.", language: .english, accent: "us")
        let french = Pronunciation(text: "Bonjour", language: .french, accent: nil)
        func order(_ request: Pronunciation, wordService: TTSServiceType?, explicit: TTSServiceType? = nil)
            -> [TTSServiceType] {
            TTSServiceType.playbackOrder(
                for: request, primary: .offline, fallback: .bing, englishWord: wordService, explicit: explicit
            )
        }
        #expect(order(word, wordService: .youdao) == [.youdao, .offline, .bing, .apple])
        #expect(order(word, wordService: nil) == [.offline, .bing, .apple])
        #expect(order(british, wordService: .youdao) == [.youdao, .bing, .apple])
        #expect(order(sentence, wordService: .youdao) == [.offline, .bing, .apple])
        #expect(order(french, wordService: .youdao) == [.bing, .apple])
        #expect(order(word, wordService: .youdao, explicit: .bing) == [.bing, .apple])
        #expect(order(british, wordService: .youdao, explicit: .offline) == [.apple])
        #expect(order(word, wordService: .youdao, explicit: .apple) == [.apple])
        #expect(TTSServiceType.playbackOrder(
            for: word, primary: .bing, fallback: .youdao, englishWord: .offline
        ) == [.offline, .bing, .youdao, .apple])
        let chinese = Pronunciation(text: "今天是星期几？", language: .simplifiedChinese, accent: nil)
        #expect(TTSServiceType.playbackOrder(
            for: chinese, primary: .youdao, fallback: .offline, englishWord: .youdao
        ) == [.youdao, .offline, .apple])
        #expect(TTSServiceType.playbackOrder(
            for: british, primary: .youdao, fallback: .offline, englishWord: .youdao
        ) == [.youdao, .apple])
        #expect(TTSServiceType.playbackOrder(
            for: chinese, primary: .apple, fallback: .offline, englishWord: nil
        ) == [.apple, .offline])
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
