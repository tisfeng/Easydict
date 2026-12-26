//
//  StringCodeSplittingTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2025/1/29.
//  Copyright © 2025 izual. All rights reserved.
//

@testable import Easydict
import Testing

/// Tests for String code text splitting extensions
@Suite("String Code Splitting", .tags(.utilities, .unit))
struct StringCodeSplittingTests {
    @Test("Camel case text splitting", arguments: [
        ("anchoredDraggableState", "anchored Draggable State"),
        ("AnchoredDraggableState", "Anchored Draggable State"),
        ("GetHTTP", "Get HTTP"),
        ("GetHTTPCode", "Get HTTP Code"),
        ("simpleWord", "simple Word"),
        ("", ""),
        ("XMLHttpRequest", "XML Http Request"),
    ])
    func camelCaseTextSplitting(input: String, expected: String) {
        #expect(input.splitCamelCaseText() == expected)
    }

    @Test("Code splitting combines naming styles and collapses separators", arguments: [
        ("anchored_draggable_state", "anchored draggable state"),
        ("getUserID_parseJSONResponse", "get User ID parse JSON Response"),
        ("__multiple___underscores__", "multiple underscores"),
    ])
    func codeTextSplitting(input: String, expected: String) {
        #expect(input.splitCodeText() == expected)
    }
}
