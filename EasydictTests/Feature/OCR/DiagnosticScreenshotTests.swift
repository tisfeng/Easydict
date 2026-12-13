//
//  DiagnosticScreenshotTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/09.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

@MainActor
@Suite("Diagnostic Screenshot Retention", .tags(.unit))
struct DiagnosticScreenshotTests {
    @Test("Keeps the ten latest captures and only prunes diagnostic screenshots")
    func testRetainsRecentScreenshots() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }

        let legacy = directory.appendingPathComponent("snip_image.png")
        let cropped = directory.appendingPathComponent("ocr_cropped_image.png")
        let image = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.white.setFill()
            NSBezierPath.fill(rect)
            return true
        }
        let png = try #require(image.pngData())
        try png.write(to: legacy)
        try png.write(to: cropped)

        let firstDate = Date().addingTimeInterval(-60)
        try fileManager.setAttributes([.modificationDate: firstDate], ofItemAtPath: legacy.path)
        var retained = Set([legacy.lastPathComponent, cropped.lastPathComponent])
        var saved: [String] = []
        for index in 1 ... 11 {
            Screenshot.saveDiagnosticScreenshot(image, in: directory)
            let files = try Set(fileManager.contentsOfDirectory(atPath: directory.path))
            let name = try #require(files.subtracting(retained).first)
            #expect(name.range(
                of: #"^snip_image_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}\.[0-9]{2}\.[0-9]{2}\.[0-9]{3}(_[0-9A-F-]+)?\.png$"#,
                options: .regularExpression
            ) != nil)
            let latest = directory.appendingPathComponent(name)
            #expect(NSImage(contentsOf: latest)?.size == image.size)
            try fileManager.setAttributes(
                [.modificationDate: firstDate.addingTimeInterval(Double(index))], ofItemAtPath: latest.path
            )
            saved.append(name)
            retained = Set(saved.suffix(10)).union([cropped.lastPathComponent])
            if index < 10 {
                retained.insert(legacy.lastPathComponent)
            }
            #expect(files == retained)
        }
    }
}
