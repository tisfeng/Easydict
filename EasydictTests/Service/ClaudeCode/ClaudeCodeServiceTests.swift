//
//  ClaudeCodeServiceTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Testing

@Suite("ClaudeCodeService", .serialized)
struct ClaudeCodeServiceTests {
    @Test("local Claude CLI translates through the real service path", .tags(.requiresLocalEnvironment))
    func localTranslation() async {
        let service = ClaudeCodeService()
        let result = await service.validate()
        #expect(result.error == nil)
        #expect(!(result.translatedText ?? "").isEmpty)
    }
}
