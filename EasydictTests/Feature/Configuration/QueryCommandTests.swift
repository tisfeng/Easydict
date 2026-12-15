//
//  QueryCommandTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("Query field commands", .tags(.unit))
struct QueryCommandTests {
    @Test("Only recognized schemes consume query input")
    func schemes() {
        #expect(QueryCommand("https://example.com") == nil)
        #expect(QueryCommand("text easydict://resetUserDefaultsData") == nil)
        #expect(QueryCommand(" easydictd://notACommand ") == .invalid)
        #expect(QueryCommand("easydict://readValueOfKey?Google-QueryTextType") == .read("Google-QueryTextType"))
    }

    @Test("Decoded values keep embedded delimiters and later duplicates win for allowed keys")
    func writes() {
        let text = "easydict://writeKeyValue?Google-QueryTextType=1&unknown=2&Google-QueryTextType=3&EZCaiyunToken=x%3Dy%26z"
        #expect(QueryCommand(text) == .write(["Google-QueryTextType": "3", "EZCaiyunToken": "x=y&z"]))
        #expect(QueryCommand("easydictd://writeKeyValue?GoogleProxy-key=1&Unrelated-window0=1") == .write([:]))
    }
}
