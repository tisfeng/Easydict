//
//  LaunchArgumentsTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("Application launch arguments", .tags(.unit))
struct LaunchArgumentsTests {
    @Test("System arguments coexist with both spellings of query and detection options")
    func mixedArguments() throws {
        let parsed = try LaunchArguments.parseForLaunch([
            "-NSDocumentRevisionsDebugMode", "YES", "-q", "hello world", "--queryText=again",
            "--detectText=中文", "-d", "again", "-psn_0_1234",
        ])
        #expect(parsed.queryText.first == "hello world")
        #expect(parsed.detectText.first == "中文")
        #expect(!parsed.help)
    }

    @Test("Help remains a GUI launch option", arguments: ["-h", "--help"])
    func help(_ option: String) throws {
        let parsed = try LaunchArguments.parseForLaunch(["-q=test", option])
        #expect(parsed.help)
    }

    @Test("External query URLs preserve punctuation and decode exactly once", arguments: [
        ("easydict://query?text=Agent Mode & Auto Context", "Agent Mode & Auto Context"),
        ("easydictd://query?text=你好%20世界%252F", "你好 世界%2F"),
        ("easydict://query?text=hello+world%2B", "hello world+"),
        ("easydict://query?text=Easydict: a dictionary", "Easydict: a dictionary"),
        ("easydict://query?text=good%2Fgirl", "good/girl"),
        ("easydict://query?text=release.1/foo#bar", "release.1/foo#bar"),
    ])
    func externalQuery(_ rawURL: String, _ expected: String) {
        #expect(QueryURL.text(from: rawURL) == expected)
    }

    @Test("Reject implicit, unknown and nested query routes", arguments: [
        "easydict://hello",
        "easydictd://unknown?text=hello",
        "easydict://query?text=",
        "easydict://query?text=easy%EF%BF%BCdict%3A%2F%2Fquery%3Ftext=example",
        "easydict://query?text=easydictd%3A%2F%2Fexample",
    ])
    func rejectedURL(_ rawURL: String) {
        #expect(QueryURL.text(from: rawURL) == nil)
    }

    @Test("An incomplete option does not drop a valid query or consume a system flag")
    func missingValue() throws {
        let parsed = try LaunchArguments.parseForLaunch(["-q=one", "-d", "-NSFoo", "YES", "--", "-d", "ignored"])
        #expect(parsed.queryText == ["one"])
        #expect(parsed.detectText.isEmpty)
    }
}
