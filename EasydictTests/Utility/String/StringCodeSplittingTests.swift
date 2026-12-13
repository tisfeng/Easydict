//
//  StringCodeSplittingTests.swift
//  EasydictTests
//
//  Created by Claude on 2025/1/29.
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

    @Test("Snake case text splitting", arguments: [
        ("anchored_draggable_state", "anchored draggable state"),
        ("simple_word", "simple word"),
        ("already spaced", "already spaced"),
        ("", ""),
        ("multiple___underscores", "multiple   underscores"),
    ])
    func snakeCaseTextSplitting(input: String, expected: String) {
        #expect(input.splitSnakeCaseText() == expected)
    }

    @Test("Generic code text splitting", arguments: [
        ("anchored_draggable_state", "anchored draggable state"),
        ("GetHTTPCode", "Get HTTP Code"),
        ("anchoredDraggableState", "anchored Draggable State"),
        ("XMLHttpRequest", "XML Http Request"),
        ("getUserID", "get User ID"),
        ("parseJSONResponse", "parse JSON Response"),
        ("", ""),
        ("a_b_c", "a b c"),
    ])
    func codeTextSplitting(input: String, expected: String) {
        #expect(input.splitCodeText() == expected)
    }
}
