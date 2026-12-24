//
//  SSEEventParserTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

struct SSEEventParserTests {
    @Test("Preserves UTF-8 and multiline payloads across LF and CRLF events")
    func fragmentedEvents() {
        var parser = SSEEventParser()
        let stream = "\r\nevent: delta\r\ndata: 你🌏\r\ndata: 好\r\n\r\n\ndata: [DONE]\n\ndata: partial\n"
        let events = stream.utf8.compactMap { parser.append($0) }
        #expect(events == ["event: delta\ndata: 你🌏\ndata: 好", "data: [DONE]"])
    }

    @Test("An invalid UTF-8 frame cannot swallow a subsequent valid event")
    func malformedFrame() {
        var parser = SSEEventParser()
        let bytes = [0xFF, 0x0A, 0x0A] + Array("data: ok\n\n".utf8)
        let events = bytes.compactMap { parser.append($0) }
        #expect(events == ["data: ok"])
    }
}
