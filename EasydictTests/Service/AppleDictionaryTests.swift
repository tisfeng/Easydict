//
//  AppleDictionaryTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/9/16.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - AppleDictionaryTests

@Suite("Apple Dictionary", .tags(.apple, .unit))
struct AppleDictionaryTests {
    // MARK: Internal

    @Test("Ignores unavailable dictionary names")
    func ignoresUnavailableDictionaryNames() {
        #expect(AppleDictionary(dictionaryNames: ["com.easydict.missing-dictionary"]).appleDictionaryNames.isEmpty)
    }

    @Test("Handles dictionaries without a resource URL")
    func handlesDictionaryWithoutResourceURL() {
        let html = AppleDictionary(dictionaryNames: []).queryAllIframeHTMLResult(
            ofWord: "test", fromToLanguages: nil, inDictionaries: [MissingURLDictionary()]
        )
        #expect(html?.contains("Dictionary definition") == true)
    }

    @Test("Leaves the active dictionary list to DictionaryServices")
    func leavesActiveDictionaryListToDictionaryServices() throws {
        typealias GetActiveDictionaries = @convention(c) () -> Unmanaged<CFArray>?
        // RTLD_DEFAULT, which Swift does not import: search the images the app has loaded.
        let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "DCSGetActiveDictionaries"))
        let getActiveDictionaries = unsafeBitCast(symbol, to: GetActiveDictionaries.self)

        let dictionaries = TTTDictionary.activeDictionaries()
        // DictionaryServices returns the same array on every call and writes it to its cache, so reading it again
        // crashes if the wrapper released it.
        let activeList = try #require(getActiveDictionaries()?.takeUnretainedValue())
        #expect((activeList as NSArray).count == dictionaries.count)
    }

    @Test("Embeds local dictionary audio", arguments: [false, true])
    func embedsLocalDictionaryAudio(absolute: Bool) throws {
        try withDictionaryFixture { _, contents, resources in
            for root in [contents, resources] {
                let audio = root.appendingPathComponent("exam__gb_1.ogg")
                let data = Data("dictionary pronunciation".utf8)
                try data.write(to: audio)
                defer { try? FileManager.default.removeItem(at: audio) }
                let dataURL = "data:audio/ogg;base64,\(data.base64EncodedString())"
                let html = try renderAudio(path: absolute ? audio.path : audio.lastPathComponent, contents: contents)
                #expect(html.contains("new Audio('\(dataURL)').play()"))
                #expect(html.contains("<audio src=\"\(dataURL)\""))
            }
        }
    }

    @Test("Rejects audio outside dictionary contents and URL schemes")
    func rejectsUnsafeAudioPaths() throws {
        try withDictionaryFixture { directory, contents, _ in
            let sibling = directory.appendingPathComponent("Test.dictionary/Contents-other")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            let outside = sibling.appendingPathComponent("exam.ogg")
            let inside = contents.appendingPathComponent("exam.ogg")
            try Data("outside audio".utf8).write(to: outside)
            try Data("inside audio".utf8).write(to: inside)
            let symlink = contents.appendingPathComponent("escaped.ogg")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)

            let rejectedPaths = [
                outside.path, contents.path + "/../Contents-other/exam.ogg", "../Contents-other/exam.ogg",
                symlink.path, symlink.lastPathComponent, "/" + inside.path,
                inside.absoluteString, "https://example.com/exam.ogg", contents.path,
            ]
            for path in rejectedPaths {
                let html = try renderAudio(path: path, contents: contents)
                #expect(!html.contains("data:audio/"), "Rejected path: \(path)")
                #expect(html.contains("new Audio('\(path)').play()"))
            }
        }
    }

    @Test("Embeds only small font-face fonts")
    func embedsSmallFontFaceFonts() throws {
        try withDictionaryFixture { _, contents, resources in
            let fonts = resources.appendingPathComponent("fonts")
            try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
            let iconFont = Data("icon font".utf8)
            try iconFont.write(to: fonts.appendingPathComponent("icon.ttf"))
            try Data(count: 512 * 1024 + 1).write(to: fonts.appendingPathComponent("text.woff"))
            try Data("image".utf8).write(to: fonts.appendingPathComponent("icon.png"))

            let html = try render(
                entryHTML: """
                <style>
                @font-face { font-family: icon; src: url('fonts/missing.ttf'), url("fonts/icon.ttf"); }
                @font-face { font-family: text; src: url("fonts/text.woff"); }
                @font-face { font-family: image; src: url(fonts/icon.png); }
                .speaker { background: url("fonts/icon.ttf"); }
                </style>
                """,
                contents: contents
            )
            #expect(html.contains(";base64,\(iconFont.base64EncodedString())\")"))
            #expect(html.contains("url('fonts/missing.ttf')"))
            #expect(html.contains("url(\"fonts/text.woff\")"))
            #expect(html.contains("url(fonts/icon.png)"))
            #expect(html.contains("background: url(\"fonts/icon.ttf\")"))
        }
    }

    // MARK: Private

    private func withDictionaryFixture(_ body: (URL, URL, URL) throws -> ()) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = directory.appendingPathComponent("Test.dictionary/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try body(directory, contents, resources)
    }

    private func renderAudio(path: String, contents: URL) throws -> String {
        try render(
            entryHTML: #"<a href="javascript:new Audio('\#(path)').play();">Play</a><audio src="\#(path)" controls></audio>"#,
            contents: contents
        )
    }

    private func render(entryHTML: String, contents: URL) throws -> String {
        let dictionary = AudioDictionary(url: contents.deletingLastPathComponent(), html: entryHTML)
        let html = AppleDictionary(dictionaryNames: []).queryAllIframeHTMLResult(
            ofWord: "test", fromToLanguages: nil, inDictionaries: [dictionary]
        )
        return try #require(html).unescapedXMLString()
    }
}

// MARK: - AudioDictionary

private final class AudioDictionary: TTTDictionary {
    // MARK: Lifecycle

    init(url: URL, html: String) { self.url = url; self.entryHTML = html; super.init() }

    // MARK: Internal

    override var name: String { "Audio Dictionary" }
    override var shortName: String { "Audio" }
    override var identifier: String? { "com.easydict.audio-test" }
    override var dictionaryURL: URL? { url }

    override func entries(forSearchTerm term: String) -> [TTTDictionaryEntry] { [StubDictionaryEntry(html: entryHTML)] }

    // MARK: Private

    private let url: URL
    private let entryHTML: String
}

// MARK: - MissingURLDictionary

private final class MissingURLDictionary: TTTDictionary {
    override var name: String { "Missing URL Dictionary" }
    override var shortName: String { "Missing URL" }
    override var identifier: String? { "com.easydict.missing-url" }
    override var dictionaryURL: URL? { nil }

    override func entries(forSearchTerm term: String) -> [TTTDictionaryEntry] { [StubDictionaryEntry()] }
}

// MARK: - StubDictionaryEntry

private final class StubDictionaryEntry: TTTDictionaryEntry {
    // MARK: Lifecycle

    init(html: String = "<div>Dictionary definition</div>") { self.entryHTML = html; super.init() }

    // MARK: Internal

    override var headword: String { "test" }
    override var text: String { "Dictionary definition" }
    override var htmlWithAppCSS: String { entryHTML }

    // MARK: Private

    private let entryHTML: String
}
