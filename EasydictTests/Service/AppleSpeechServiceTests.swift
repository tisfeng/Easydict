//
//  AppleSpeechServiceTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/3/19.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Unit tests for Apple speech voice selection heuristics.
@Suite("Apple Speech Service", .tags(.apple, .unit))
struct AppleSpeechServiceTests {
    @Test("Selects voice by quality priority and falls back cleanly", arguments: [
        (
            [
                "com.apple.voice.compact.en-US.Samantha",
                "com.apple.voice.enhanced.en-US.Ava",
                "com.apple.voice.premium.en-US.Ava",
            ],
            "com.apple.voice.premium.en-US.Ava" as String?
        ),
        (
            ["com.apple.voice.compact.en-US.Samantha", "com.apple.voice.enhanced.en-US.Ava"],
            "com.apple.voice.enhanced.en-US.Ava"
        ),
        (
            ["com.apple.eloquence.en-US.Eddy", "com.apple.voice.compact.en-US.Samantha"],
            "com.apple.voice.compact.en-US.Samantha"
        ),
        (
            ["com.apple.speech.synthesis.voice.Albert", "com.apple.voice.compact.zh-CN.Tingting"],
            "com.apple.voice.compact.zh-CN.Tingting"
        ),
        (
            ["com.apple.eloquence.en-US.Eddy", "com.apple.speech.synthesis.voice.Albert"],
            "com.apple.eloquence.en-US.Eddy"
        ),
        ([], nil),
    ])
    func preferredVoiceSelection(voiceIds: [String], expected: String?) {
        #expect(AppleSpeechService().preferredVoiceIdentifier(from: voiceIds) == expected)
    }
}
