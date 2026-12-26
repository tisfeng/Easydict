// Created by tisfeng on 2026/12/21.
// Copyright © 2026 izual. All rights reserved.

@testable import Easydict
import Foundation
import Testing

@Suite("OpenAI-compatible stream events", .tags(.unit))
struct OpenAIStreamTransportTests {
    @Test("A final chat chunk can lack its ID without losing text or the stop reason")
    func missingChunkID() throws {
        let payload = """
        {"object":"chat.completion.chunk","created":1,"model":"test",
         "choices":[{"index":0,"delta":{"content":"译文"},"finish_reason":"length"}]}
        """
        let result = try #require(try OpenAIStreamTransport().decodeEvent(dataLines: [payload]))
        #expect(result.choices.first?.delta.content == "译文")
        #expect(result.choices.first?.finishReason == .length)
    }

    @Test("Other missing fields and unrelated events still fail decoding", arguments: [
        #"{"object":"chat.completion.chunk","created":1,"model":"test"}"#,
        #"{"object":"error","created":1,"model":"test","choices":[]}"#,
        #"{"object":"chat.completion.chunk","created":1,"model":"test","choices":[],"error":"busy"}"#,
    ])
    func rejectsInvalidEvent(_ payload: String) {
        #expect(throws: (any Error).self) {
            try OpenAIStreamTransport().decodeEvent(dataLines: [payload])
        }
    }
}
