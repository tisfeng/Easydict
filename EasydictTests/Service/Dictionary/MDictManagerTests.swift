//
//  MDictManagerTests.swift
//  EasydictTests
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("MDict grant lifecycle", .tags(.unit))
struct MDictManagerTests {
    @Test("Replacing the MDX invalidates old grants even when the path is reused")
    func replacement() throws {
        let html = #"<img src="photo.png">"#
        try MDictReaderTests.withDictionary([("word", html)], files: ["photo.png": "a"]) { url, _ in
            let root = url.deletingLastPathComponent()
            let access = try #require(MDictResourceAccess(mdxURL: url, selection: [root]))
            let original = try MDictDictionary(mdxURL: url, resourceAccess: access)
            #expect(try original.lookup("word")?.contains("data:image/png;") == true)
            try MDictReaderTests.dictionaryData([("word", html)]).write(to: url, options: .atomic)
            let replacement = try MDictDictionary(mdxURL: url, resourceAccess: access)
            #expect(try replacement.lookup("word") == html)
            let renewed = try #require(access.renewed(for: url))
            let authorized = try MDictDictionary(mdxURL: url, resourceAccess: renewed)
            #expect(try authorized.lookup("word")?.contains("data:image/png;") == true)
        }
    }
}
