//
//  TestSuites.swift
//  EasydictSwiftTests
//
//  Created by tisfeng on 2025/7/3.
//  Copyright © 2025 izual. All rights reserved.
//

import Testing

// MARK: - Test Tags

extension Tag {
    // MARK: - Functional Area Tags

    @Tag static var ocr: Self
    @Tag static var apple: Self
    @Tag static var system: Self
    @Tag static var utilities: Self
    @Tag static var screenshot: Self
    @Tag static var markdown: Self

    // MARK: - Test Type Tags

    /// Unit tests: fast, no external dependencies.
    @Tag static var unit: Self

    /// Integration tests: component collaboration, may have external dependencies.
    @Tag static var integration: Self

    /// Tests that require developer credentials, an installed CLI, or external local files.
    @Tag static var requiresLocalEnvironment: Self

    /// Performance tests: execution speed or memory benchmarks.
    @Tag static var performance: Self
}
