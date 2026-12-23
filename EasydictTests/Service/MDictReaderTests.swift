//
//  MDictReaderTests.swift
//  EasydictTests
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing
import zlib

// MARK: - MDictReaderTests

/// Tests for the MDict binary format parser utilities (decompression, binary reading, key index).
@Suite("MDict Reader", .tags(.unit))
struct MDictReaderTests {
    // MARK: Internal

    // MARK: - Header, Encoding & Keyword Links

    @Test("Extracts XML header attributes, encrypted flags, and decodes preferred encoding")
    func headerAndEncodingHelpers() throws {
        let header = #"<Dictionary GeneratedByEngineVersion="2.0" Format="Html" "#
            + #"KeyCaseSensitive="No" Encoding="utf-8" Title="Test Dict" />"#
        #expect(MDictReader.extractAttribute("Format", from: header) == "Html")
        #expect(MDictReader.extractAttribute("Title", from: header) == "Test Dict")
        #expect(MDictReader.extractAttribute("KeyCaseSensitive", from: header) == "No")
        #expect(MDictReader.extractAttribute("Missing", from: header) == nil)

        for (raw, expected) in [("0", 0), ("No", 0), ("2", 2), ("Yes", 1)] {
            #expect(MDictReader.parseEncryptedValue(raw) == expected)
        }

        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let data = try #require("发音样式".data(using: encoding))
        #expect(MDictDictionary.decodeResourceText(data, preferredEncoding: encoding) == "发音样式")
    }

    @Test(
        "External MDX and MDD lookup flow",
        .tags(.requiresLocalEnvironment),
        .enabled(
            if: MDictReaderTests.externalDictionaryURLs != nil,
            "Set EASYDICT_MDICT_INTEGRATION_MDX and EASYDICT_MDICT_INTEGRATION_MDD to local dictionary paths."
        )
    )
    func testExternalMDictLookupFlow() throws {
        let (mdxURL, mddURL) = try #require(Self.externalDictionaryURLs)
        let reader = try MDictReader(url: mdxURL)
        let definitions = try ["hello", "apple", "good", "test", "dictionary"].compactMap { try reader.lookup($0) }

        #expect(!definitions.isEmpty)
        #expect(definitions.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        guard let resourceKey = definitions.compactMap(Self.firstResourceKey(in:)).first else {
            Issue.record("Expected at least one local resource reference")
            return
        }
        let resource = try MDictDictionary(mdxURL: mdxURL, mddURLs: [mddURL]).lookupResource(resourceKey)
        #expect(resource?.isEmpty == false)
    }

    @Test("Resolves keyword link records, duplicate keys, and skips fuzzy fallback on link targets")
    func keywordLinkResolution() throws {
        for (records, query, expected) in [
            (
                [("book", "<div>book definition</div>"), ("books", "@@@LINK=book")],
                "books",
                "<div>book definition</div>"
            ),
            (
                [
                    ("book", "<div>book definition</div>"),
                    ("books", "@@@LINK=book"),
                    ("books", "<div>books variant</div>"),
                ],
                "books",
                "<div>book definition</div>\n<div>books variant</div>"
            ),
            ([("alias", "@@@LINK=boook"), ("book", "<div>book definition</div>")], "alias", "@@@LINK=boook"),
        ] {
            try Self.withDictionary(records) { mdx, _ in
                let actual = try MDictDictionary(mdxURL: mdx).lookup(query)
                #expect(actual == expected)
            }
        }

        #expect(MDictDictionary.linkedKeyword(in: "\n@@@LINK=heads-up\n") == "heads-up")
        #expect(MDictDictionary.linkedKeyword(in: "@@@LINK=  book  ") == "book")
        #expect(MDictDictionary.linkedKeyword(in: "<div>book</div>") == nil)
    }

    // MARK: - Decompression, Digest, Search & Binary Reading

    @Test("Decompression handles zlib, uncompressed, LZO literal/back-reference, and rejects unsupported types")
    func decompressionCases() throws {
        let zlibOriginal = Data("Hello, MDict decompression test!".utf8)
        #expect(try MDictReader.decompressBlock(
            Data([0x02, 0, 0, 0, 0, 0, 0, 0]) + zlibCompress(zlibOriginal),
            decompressedSize: zlibOriginal.count
        ) == zlibOriginal)

        let rawPayload = Data("raw data".utf8)
        #expect(try MDictReader
            .decompressBlock(uncompressedBlock(rawPayload), decompressedSize: rawPayload.count) == rawPayload)

        let lzoLiteral = Data("Hello, LZO!".utf8)
        let lzoCompressed = Data([UInt8(lzoLiteral.count + 17)]) + lzoLiteral + Data([0x11, 0x00, 0x00])
        #expect(try MDictReader.decompressBlock(
            Data([0x01, 0, 0, 0, 0, 0, 0, 0]) + lzoCompressed,
            decompressedSize: lzoLiteral.count
        ) == lzoLiteral)

        let lzoBackref = Data([0x14, 0x61, 0x62, 0x63, 0x09, 0x00, 0x63, 0x09, 0x00, 0x63, 0x11, 0x00, 0x00])
        #expect(try MDictReader
            .decompressBlock(Data([0x01, 0, 0, 0, 0, 0, 0, 0]) + lzoBackref, decompressedSize: 9) ==
            Data("abcabcabc".utf8))

        #expect(throws: MDictError.self) {
            try MDictReader.decompressBlock(Data([0x03, 0, 0, 0, 0, 0, 0, 0]) + Data("data".utf8), decompressedSize: 4)
        }

        let zlibHeader = Data([0x02, 0, 0, 0, 0, 0, 0, 0])
        let emptyBlock = try zlibHeader + zlibCompress(Data())
        #expect(try MDictReader.decompressBlock(emptyBlock, decompressedSize: 0).isEmpty)
        let oneByteBlock = try zlibHeader + zlibCompress(Data([0]))
        #expect(throws: MDictError.self) {
            try MDictReader.decompressBlock(oneByteBlock, decompressedSize: 0)
        }
        for size in [0, 4] {
            #expect(throws: MDictError.self) {
                try MDictReader.decompressBlock(zlibHeader, decompressedSize: size)
            }
        }
    }

    @Test("Decrypt header preservation, RIPEMD-128 vectors, search index, inflection, and binary helpers")
    func digestIndexInflectionAndBinaryHelpers() {
        let encrypted = Data([0x02, 0, 0, 0, 0xE9, 0x04, 0x8C, 0xE8, 0xAA, 0xBB, 0xCC, 0xDD])
        #expect(MDictReader.decryptKeyBlockInfo(encrypted).prefix(8) == encrypted.prefix(8))

        for (input, digest) in [
            ("", "cdf26213a150dc3ecb610f18f6b38b46"),
            ("a", "86be7afa339d0fc7cfc785e72f578d33"),
            ("abc", "c14a12199c66e4ba84636b0f69144c77"),
        ] {
            #expect(hex(MDictReader.ripemd128Digest(Data(input.utf8))) == digest)
        }

        let entries = ["apple", "application", "pineapple", "banana"].enumerated().map {
            MDictKeyEntry(word: $0.element, recordOffset: UInt64($0.offset), globalIndex: $0.offset)
        }
        let index = MDictSearchIndex(entries: entries, caseSensitive: false)
        #expect(Array(index.candidates(for: "app", limit: 3).prefix(2)) == ["apple", "application"])
        #expect(index.candidates(for: "eap", limit: 3).first == "pineapple")
        #expect(index.candidates(for: "applf", limit: 3).contains("apple"))

        #expect(MDictInflection.candidates(for: "studies").contains("study"))
        #expect(MDictInflection.candidates(for: "running").contains("run"))
        #expect(MDictInflection.candidates(for: "larger").contains("large"))

        #expect(MDictReader.readUInt32BE(Data([0x00, 0x01, 0x00, 0x00]), at: 0) == 0x0001_0000)
        #expect(MDictReader.readUInt64BE(Data([0, 0, 0, 0, 0, 0x01, 0, 0]), at: 0) == 0x0000_0000_0001_0000)
        #expect(MDictReader.findNullTerminator(Data([0x41, 0x42, 0x00, 0x43]), from: 0, terminatorSize: 1) == 2)
        #expect(MDictReader
            .findNullTerminator(Data([0x41, 0x00, 0x42, 0x00, 0x00, 0x00]), from: 0, terminatorSize: 2) == 4)
    }

    @Test("Truncated MDX throws instead of crashing")
    func testTruncatedMDXThrows() throws {
        var data = Self
            .headerPrefix(header: #"<Dictionary GeneratedByEngineVersion="2.0" Format="Html" Encoding="utf-8" />"#)
        data.append(Data([0x00, 0x01]))
        let url = Self.temporaryMDXURL()
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: MDictError.self) { try MDictReader(url: url) }
    }

    // MARK: Private

    private static var externalDictionaryURLs: (mdx: URL, mdd: URL)? {
        let env = ProcessInfo.processInfo.environment
        guard let mdx = env["EASYDICT_MDICT_INTEGRATION_MDX"], !mdx.isEmpty,
              let mdd = env["EASYDICT_MDICT_INTEGRATION_MDD"], !mdd.isEmpty else { return nil }
        return (URL(fileURLWithPath: mdx), URL(fileURLWithPath: mdd))
    }

    private static func firstResourceKey(in html: String) -> String? {
        let patterns = [
            #"(?i)(?:src|href|poster)\s*=\s*["']([^"']+\.(?:css|js|png|jpg|jpeg|gif|svg|webp|mp3|wav|ogg))["']"#,
            #"(?i)sound://([^"'\s)<>]+)"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            let key = String(html[range]), lower = key.lowercased()
            if !lower.hasPrefix("http://"), !lower.hasPrefix("https://"), !lower.hasPrefix("data:"),
               !lower.hasPrefix("#") {
                return key
            }
        }
        return nil
    }

    private static func headerPrefix(header: String) -> Data {
        let headerData = Data(header.utf16LittleEndianBytes)
        var data = Data()
        data.appendUInt32BE(UInt32(headerData.count))
        data.append(headerData)
        data.append(Data([0, 0, 0, 0]))
        return data
    }

    private static func temporaryMDXURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mdx")
    }

    private static func withDictionary(
        _ records: [(String, String)],
        attributes: String = "",
        utf16: Bool = false,
        files: [String: String] = [:],
        archive: [String: String] = [:],
        check: (URL, [URL]) throws -> ()
    ) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for (key, value) in files {
            let url = root.appendingPathComponent(key)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(value.utf8).write(to: url)
        }

        let mdx = root.appendingPathComponent("Fixture.mdx")
        try dictionaryData(records, attributes: attributes, utf16: utf16).write(to: mdx)
        let mdd = root.appendingPathComponent("Fixture.mdd")
        if !archive.isEmpty {
            try dictionaryData(archive.map { ($0.key, $0.value) }, isArchive: true).write(to: mdd)
        }
        try check(mdx, archive.isEmpty ? [] : [mdd])
    }

    private static func dictionaryData(
        _ records: [(String, String)],
        attributes: String = "",
        utf16: Bool = false,
        isArchive: Bool = false
    )
        -> Data {
        let ordered = records.enumerated()
            .sorted { $0.element.0 == $1.element.0 ? $0.offset < $1.offset : $0.element.0 < $1.element.0 }
            .map { (key: $0.element.0, value: $0.element.1) }
        let element = isArchive ? "Library_Data" : "Dictionary"
        let encoding = utf16 ? "utf-16" : "utf-8"
        var data = headerPrefix(
            header: #"<\#(element) GeneratedByEngineVersion="2.0" Format="Html" "#
                + #"KeyCaseSensitive="No" Encoding="\#(encoding)" Title="Test Dict" \#(attributes) />"#
        )

        var keyBlock = Data(), recordBlock = Data()
        for record in ordered {
            keyBlock.appendUInt64BE(UInt64(recordBlock.count))
            keyBlock.appendKey(record.key, utf16: utf16)
            recordBlock.append(utf16 ? Data(record.value.utf16LittleEndianBytes) : Data(record.value.utf8))
        }

        let keyBlockBytes = uncompressedBlock(keyBlock)
        var keyInfo = Data()
        keyInfo.appendUInt64BE(UInt64(ordered.count))
        keyInfo.appendKey(ordered[0].key, utf16: utf16, boundary: true)
        keyInfo.appendKey(ordered[ordered.count - 1].key, utf16: utf16, boundary: true)
        keyInfo.appendUInt64BE(UInt64(keyBlockBytes.count))
        keyInfo.appendUInt64BE(UInt64(keyBlock.count))
        let keyInfoBytes = uncompressedBlock(keyInfo)

        data.appendUInt64BE(1)
        data.appendUInt64BE(UInt64(ordered.count))
        data.appendUInt64BE(UInt64(keyInfo.count))
        data.appendUInt64BE(UInt64(keyInfoBytes.count))
        data.appendUInt64BE(UInt64(keyBlockBytes.count))
        data.append(Data([0, 0, 0, 0]))
        data.append(keyInfoBytes)
        data.append(keyBlockBytes)

        let recordBlockBytes = uncompressedBlock(recordBlock)
        data.appendUInt64BE(1)
        data.appendUInt64BE(UInt64(ordered.count))
        data.appendUInt64BE(16)
        data.appendUInt64BE(UInt64(recordBlockBytes.count))
        data.appendUInt64BE(UInt64(recordBlockBytes.count))
        data.appendUInt64BE(UInt64(recordBlock.count))
        data.append(recordBlockBytes)

        return data
    }

    private static func uncompressedBlock(_ payload: Data) -> Data { Data([0, 0, 0, 0, 0, 0, 0, 0]) + payload }

    private func uncompressedBlock(_ payload: Data) -> Data { Self.uncompressedBlock(payload) }

    private func zlibCompress(_ source: Data) throws -> Data {
        var outputSize = compressBound(uLong(source.count))
        var output = Data(count: Int(outputSize))
        let status = source.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                compress2(
                    dst.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    &outputSize,
                    src.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    uLong(source.count),
                    Z_DEFAULT_COMPRESSION
                )
            }
        }
        guard status == Z_OK else { throw MDictError.decompressionFailed }
        output.count = Int(outputSize)
        return output
    }

    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Compact entries and companion resources

extension MDictReaderTests {
    @Test("Compact styles preserve blank tags, unknown markers and record boundaries")
    func compactStyles() throws {
        let styles = "1\r\n&lt;b&gt;\r\n&lt;/b&gt;\r\n2\n&lt;br&gt;\n\n3\n\n\n"
        let parsed = MDictReader.parseStyleSheet(styles)
        #expect(parsed["1"] == MDictStyleTagPair(open: "<b>", close: "</b>"))
        #expect(parsed["2"] == MDictStyleTagPair(open: "<br>", close: ""))
        #expect(parsed["3"] == MDictStyleTagPair(open: "", close: ""))
        #expect(MDictReader.parseStyleSheet(nil).isEmpty)
        #expect(MDictReader.unescapeXMLAttribute("&amp;lt;&quot;&apos;") == "&lt;\"'")

        let records = [("mighty", "pre`9``1`mighty`2``2``3`plain`1`last`8`"), ("mighty", "next")]
        for flag in [#"Compact="Yes""#, #"Compat="yes""#, #"Compact="No""#] {
            try Self.withDictionary(records, attributes: flag + " StyleSheet=\"\(styles)\"") { mdx, _ in
                let expected = flag.contains("No") ? records[0].1 + "\nnext" : "pre`9`<b>mighty</b><br><br>plain<b>last`8`</b>\nnext"
                let actual = try MDictDictionary(mdxURL: mdx).lookup("mighty")
                #expect(actual == expected)
            }
        }
    }

    @Test("Compact headers decode numeric XML references once before grouping style lines")
    func encodedCompactStyles() throws {
        let styles = "1&#10;&lt;b&gt;&#xA;&#60;/b&#62;&#13;&#10;2&#10;&#10;&#10;3&#10;&amp;#10;&#10;&#38;lt;"
        let attributes = #"Compact="Yes" StyleSheet="\#(styles)""#
        try Self.withDictionary([("word", "`1`bold`2`plain`3`end")], attributes: attributes) { mdx, _ in
            let actual = try MDictDictionary(mdxURL: mdx).lookup("word")
            #expect(actual == "<b>bold</b>plain&#10;end&lt;")
        }
    }

    @Test("Inline and companion scripts resolve media assignments without rewriting rejected script sources")
    func scriptMediaAssignments() throws {
        let html = #"<script>var image = new Image(); image.src = 'icon.png';</script><script src="run.js"></script>"#
            + #"<script src="disk.png"></script>"#
        let files = ["run.js": "video.poster='disk.png';", "disk.png": "b"]
        try Self.withDictionary([("word", html)], files: files, archive: ["icon.png": "a"]) { mdx, mdd in
            let restricted = try #require(try MDictDictionary(mdxURL: mdx, mddURLs: mdd).lookup("word"))
            #expect(restricted.contains("image.src = 'data:image/png;base64,YQ=='"))
            #expect(restricted.contains(#"<script src="run.js"></script>"#))
            let access = try #require(MDictResourceAccess(mdxURL: mdx, selection: [mdx.deletingLastPathComponent()]))
            let dict = try MDictDictionary(mdxURL: mdx, mddURLs: mdd, resourceAccess: access)
            let result = try #require(try dict.lookup("word"))
            #expect(result.contains("video.poster='data:image/png;base64,Yg=='"))
            #expect(result.contains(#"<script src="disk.png"></script>"#))
        }
    }

    @Test("Resource grants follow the volume’s case sensitivity for files and directories")
    func resourceCaseSensitivity() throws {
        let html = #"<link rel="stylesheet" href="theme.css"><img src="assets/logo.png">"#
        let files = ["Theme.css": ".selected{}", "Assets/logo.png": "logo"]
        try Self.withDictionary([("word", html)], files: files) { mdx, _ in
            let root = mdx.deletingLastPathComponent()
            let selection = ["Theme.css", "Assets"].map { root.appendingPathComponent($0) }
            let access = try #require(MDictResourceAccess(mdxURL: mdx, selection: selection))
            let css = root.appendingPathComponent("theme.css")
            let sensitive = !FileManager.default.fileExists(atPath: css.path)
            if sensitive {
                try Data(".other{}".utf8).write(to: css)
                let assets = root.appendingPathComponent("assets")
                try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
                try Data("other".utf8).write(to: assets.appendingPathComponent("logo.png"))
            }
            let dictionary = try MDictDictionary(mdxURL: mdx, resourceAccess: access)
            let result = try #require(try dictionary.lookup("word"))
            if sensitive {
                #expect(result == html)
            } else {
                #expect(result.contains("<style>.selected{}</style>"))
                #expect(result.contains("data:image/png;base64,bG9nbw=="))
            }
        }
    }

    @Test("Existing records default to no additional access and persist only the user's selection")
    func resourceSelection() throws {
        let legacy = #"{"mdxPath":"Fixture.mdx","mddPaths":[],"enabled":true,"title":"Fixture"}"#
        var record = try JSONDecoder().decode(MDictDictionaryRecord.self, from: Data(legacy.utf8))
        #expect(record.resourceAccess == nil)

        let html = #"<link rel="stylesheet" href="theme.css"><script src="run.js"></script>"#
            + #"<img src="assets/logo.png"><img src="assets2/photo.jpg"><img src="other.png">"#
        let files = [
            "theme.css": ".selected{}", "run.js": "run()", "Fixture.css": ".base{}",
            "assets/logo.png": "logo", "assets2/photo.jpg": "photo", "other.png": "other",
        ]
        try Self.withDictionary([("word", html)], files: files) { mdx, _ in
            let root = mdx.deletingLastPathComponent()
            let actual = try MDictDictionary(mdxURL: mdx).lookup("word")
            #expect(actual == "<style>.base{}</style>" + html)
            #expect(MDictResourceAccess(mdxURL: mdx, selection: [root.deletingLastPathComponent()]) == nil)
            let selected = ["theme.css", "assets"].map { root.appendingPathComponent($0) }
            record.resourceAccess = MDictResourceAccess(mdxURL: mdx, selection: selected)
            #expect(record.resourceAccess != nil)
            let saved = try JSONEncoder().encode(record)
            let restored = try JSONDecoder().decode(MDictDictionaryRecord.self, from: saved)
            let dictionary = try MDictDictionary(mdxURL: mdx, resourceAccess: restored.resourceAccess)
            let result = try #require(try dictionary.lookup("word"))
            #expect(result.contains("<style>.selected{}</style>"))
            #expect(result.contains("data:image/png;base64,bG9nbw=="))
            #expect(result.contains(#"<script src="run.js"></script>"#))
            #expect(result.contains(#"<img src="assets2/photo.jpg"><img src="other.png">"#))
        }
    }

    @Test("Granted folders still reject symlinks, absolute paths, escapes and non-assets")
    func fileBoundaries() throws {
        let html = #"<img src="link.png"><img src="sub/logo.png"><img src="/logo.png"><img src="x.txt">"#
            + #"<img src="%2E%2e/logo.png"><img src="logo.png%00.jpg"><script src="logo.png"></script>"#
            + #"<link rel="stylesheet" href="large.css"><style>p{background:url(../logo.png)}</style>"#
        try Self.withDictionary([("word", html)], files: ["logo.png": "logo", "x.txt": "text"]) { mdx, _ in
            let root = mdx.deletingLastPathComponent()
            for (name, target) in [("link.png", "logo.png"), ("sub", "."), ("Fixture.css", "x.txt")] {
                try FileManager.default.createSymbolicLink(
                    atPath: root.appendingPathComponent(name).path,
                    withDestinationPath: target
                )
            }
            try Data(repeating: 65, count: 8 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("large.css"))
            let access = try #require(MDictResourceAccess(mdxURL: mdx, selection: [root]))
            let actual = try MDictDictionary(mdxURL: mdx, resourceAccess: access).lookup("word")
            #expect(actual == html)
        }
    }

    @Test("External UTF-8 and BOM-marked files keep their own encoding with a UTF-16 MDX")
    func externalTextEncoding() throws {
        let html = #"<link rel="stylesheet" href="theme.css"><script defer nonce="old" src="run.js"></script>"#
        let files = ["theme.css": "body{color:red;}", "run.js": "play('你好');"]
        try Self.withDictionary([("word", html)], utf16: true, files: files) { mdx, _ in
            let root = mdx.deletingLastPathComponent()
            let css = Data([0xFE, 0xFF]) + (try #require("p{color:blue}".data(using: .utf16BigEndian)))
            try css.write(to: root.appendingPathComponent("Fixture.css"))
            let access = try #require(MDictResourceAccess(mdxURL: mdx, selection: [root]))
            let result = try #require(try MDictDictionary(mdxURL: mdx, resourceAccess: access).lookup("word"))
            #expect(result == #"<style>p{color:blue}</style><style>body{color:red;}</style>"#
                + #"<script defer nonce="easydict-mdict">play('你好');</script>"#)
        }
    }

    @Test("Only an emitted link to the same local stylesheet suppresses the basename fallback")
    func stylesheetProvenance() throws {
        let link = #"<link rel="stylesheet" href="./Fixture.css?v=1">"#
        let imported = "<style>@import url(Fixture.css);</style>"
        let records = [("link", link), ("plain", "plain"), ("import", imported)]
        for archive in [[:], ["\\Fixture.css": ".archive{}"]] {
            try Self.withDictionary(records, files: ["Fixture.css": ".local{}"], archive: archive) { mdx, mdd in
                let dictionary = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
                let fallback = "<style>.local{}</style>"
                for _ in 0 ..< 2 {
                    let style = try #require(try dictionary.lookup("import"))
                    #expect(style.hasPrefix(fallback))
                    #expect(try dictionary
                        .lookup("link") == fallback + (archive.isEmpty ? "" : "<style>.archive{}</style>"))
                    #expect(try dictionary.lookup("plain") == fallback + "plain")
                }
            }
        }
    }

    @Test("Exact archive spellings win, rooted CSS URLs stay rooted, and dotted paths cannot escape")
    func archivePaths() throws {
        let html = #"<link rel="stylesheet" href="/css/theme.css"><img src="images/icon.png"><img src="\images\icon.png">"#
        let archive = [
            "/css/theme.css": "a{background:url(/images/icon.png)}b{background:url(./icon.png)}",
            "/images/icon.png": "root", "images/icon.png": "bare", "\\images\\icon.png": "windows",
            "\\css\\images\\icon.png": "wrong", "\\css\\icon.png": "local", "\\..\\escape.png": "outside",
        ]
        try Self.withDictionary([("word", html)], archive: archive) { mdx, mdd in
            let dict = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
            #expect(try dict.lookupResource("%2Fimages%2Ficon.png?v=1#icon") == Data("root".utf8))
            #expect(try dict.lookupResource("images/icon.png") == Data("bare".utf8))
            #expect(try dict.lookupResource("\\images\\icon.png") == Data("windows".utf8))
            #expect(try dict.lookupResource("css/../images/icon.png") == Data("bare".utf8))
            #expect(try dict.lookupResource("\\..\\escape.png") == nil)
            let result = try #require(try dict.lookup("word"))
            for name in ["root", "local", "bare", "windows"] {
                #expect(result.contains("data:image/png;base64," + Data(name.utf8).base64EncodedString()))
            }
            #expect(try dict.lookup("word") == result)
        }
    }

    @Test("Linked CSS resolves from its own directory for both hits and misses")
    func stylesheetDirectories() throws {
        let link = #"<link rel="stylesheet" href="dir/theme.css">"#
        let records = ["first", "missing", "second"].map { ($0, link.replacingOccurrences(of: "dir", with: $0)) }
        let css = "p{background:url(icon.png)}"
        let files = [
            "first/theme.css": css, "missing/theme.css": css, "second/theme.css": css,
            "first/icon.png": "first", "second/icon.png": "second", "icon.png": "wrong",
        ]
        try Self.withDictionary(records, files: files) { mdx, _ in
            let access = MDictResourceAccess(mdxURL: mdx, selection: [mdx.deletingLastPathComponent()])
            let dict = try MDictDictionary(mdxURL: mdx, resourceAccess: access)
            for name in ["missing", "first", "second", "missing", "first"] {
                let target = name == "missing" ? "icon.png" : "data:image/png;base64," + Data(name.utf8)
                    .base64EncodedString()
                #expect(try dict.lookup(name) == "<style>p{background:url(\(target))}</style>")
            }
        }
    }

    @Test("Archive resources override selected files and support both nested and flattened assets")
    func archivePriority() throws {
        let link = #"<link rel="stylesheet" href="css/theme.css">"#
        let css = "p{background:url(icon.png),url(../shared.png),url(flat.png),url(../../outside.png)}"
        let files = ["css/theme.css": css, "css/icon.png": "disk"]
        let archive = [
            "\\css\\icon.png": "nested",
            "\\icon.png": "root",
            "\\shared.png": "shared",
            "\\flat.png": "flat",
        ]
        try Self.withDictionary([("word", link)], files: files, archive: archive) { mdx, mdd in
            let access = MDictResourceAccess(mdxURL: mdx, selection: [mdx.deletingLastPathComponent()])
            let result = try #require(try MDictDictionary(mdxURL: mdx, mddURLs: mdd, resourceAccess: access)
                .lookup("word"))
            for value in ["nested", "shared", "flat"] {
                #expect(result.contains("data:image/png;base64," + Data(value.utf8).base64EncodedString()))
            }
            #expect(result.contains("url(../../outside.png)"))
        }
    }

    @Test("Stylesheet-relative keys in later parts beat archive-root fallbacks")
    func splitArchiveStyles() throws {
        let link = #"<link rel="stylesheet" href="css/theme.css">"#
        let archive = [
            "css/theme.css": "p{background:url(icon.png),url(images/a.png)}",
            "icon.png": "wrong", "\\images\\a.png": "a",
        ]
        try Self.withDictionary([("word", link)], archive: archive) { mdx, mdd in
            let part = mdx.deletingPathExtension().appendingPathExtension("1.mdd")
            try Self.dictionaryData([("\\css\\icon.png", "b")], isArchive: true).write(to: part)
            let dictionary = try MDictDictionary(mdxURL: mdx, mddURLs: mdd + [part])
            for _ in 0 ..< 2 {
                let result = try #require(try dictionary.lookup("word"))
                #expect(result.contains("url(data:image/png;base64,Yg==),url(data:image/png;base64,YQ==)"))
            }
        }
    }

    @Test("Only active links suppress base CSS and media bindings work across markup and scripts")
    func inlineMediaBindings() throws {
        let comment = #"<!-- <link rel="stylesheet" href="Fixture.css"> -->"#
        let html = comment + #"<img alt="a > b" src="icon.png" srcset="icon.png 1x">"#
            + #"<button data-src="clip.mp3" onclick="document.getElementById('pic').src='icon.png'">Play</button>"#
            + "<script>var src='icon.png'; image.src=src;</script>"
        let archive = ["icon.png": "a", "clip.mp3": "b"]
        try Self.withDictionary([("word", html)], files: ["Fixture.css": ".base{}"], archive: archive) { mdx, mdd in
            let dictionary = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
            for _ in 0 ..< 2 {
                let result = try #require(try dictionary.lookup("word"))
                #expect(result.hasPrefix("<style>.base{}</style>" + comment))
                #expect(result.contains(#"src="data:image/png;base64,YQ==" srcset="data:image/png;base64,YQ== 1x""#))
                #expect(result.contains(#"data-src="data:audio/mpeg;base64,Yg==""#))
                #expect(result.contains("getElementById('pic').src='data:image/png;base64,YQ=='"))
                #expect(result.contains("var src='data:image/png;base64,YQ=='"))
            }
        }
    }

    @Test("Srcset preserves data URI commas, mixed candidates and descriptors")
    func sourceSets() throws {
        let html = #"<img srcset="a.png 1x, data:image/png;base64,Yg== 2x, c.png 3x">"#
        let expected = #"<img srcset="data:image/png;base64,YQ== 1x, data:image/png;base64,Yg== 2x, data:image/png;base64,Yw== 3x">"#
        try Self.withDictionary([("word", html)], archive: ["a.png": "a", "c.png": "c"]) { mdx, mdd in
            let actual = try MDictDictionary(mdxURL: mdx, mddURLs: mdd).lookup("word")
            #expect(actual == expected)
        }
    }

    @Test("Every CSS and HTML reference consumes budget on cold and warm lookups without starving sound")
    func resourceCounts() throws {
        let link = #"<link rel="stylesheet" href="theme.css">"#
        let images = String(repeating: #"<img src="icon.png">"#, count: 96)
        let sound = #"<a href="sound://play.mp3">play</a>"#
        let archive = ["theme.css": "p{background:url(icon.png)}", "icon.png": "image", "play.mp3": "sound"]
        try Self.withDictionary([("full", link + images + sound), ("light", link)], archive: archive) { mdx, mdd in
            let dict = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
            let first = try #require(try dict.lookup("full"))
            #expect(first.components(separatedBy: "data:image/png;").count - 1 == 96)
            #expect(first.contains("data:audio/mpeg;base64,c291bmQ="))
            #expect(try dict.lookup("full") == first)
            #expect(try dict.lookup("light")?.contains("url(data:image/png;") == true)
        }
    }

    @Test("Large bitmaps, fonts and video retain independent byte allowances")
    func resourceBytes() throws {
        let payload = String(repeating: "a", count: 600 * 1024)
        let html = #"<img src="a.bmp"><img src="a.ico"><video src="a.mp4"></video><style>p{src:url(a.woff2)}</style>"#
        let assets = ["a.bmp": payload, "a.ico": payload, "a.mp4": payload, "a.woff2": payload]
        try Self.withDictionary([("all", html), ("bmp", #"<img src="a.bmp">"#)], files: assets) { mdx, _ in
            let access = MDictResourceAccess(mdxURL: mdx, selection: [mdx.deletingLastPathComponent()])
            let dict = try MDictDictionary(mdxURL: mdx, resourceAccess: access)
            let result = try #require(try dict.lookup("all"))
            #expect(result.contains("data:image/x-icon;base64,"))
            #expect(result.contains(#"<img src="a.bmp">"#))
            #expect(result.contains("data:video/mp4;base64,"))
            #expect(result.contains("data:font/woff2;base64,"))
            #expect(try dict.lookup("bmp")?.contains("data:image/bmp;base64,") == true)
        }
    }
}

extension String {
    fileprivate var utf16LittleEndianBytes: [UInt8] { utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
}

extension Data {
    fileprivate mutating func appendUInt32BE(_ value: UInt32) {
        append(contentsOf: [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }

    fileprivate mutating func appendUInt64BE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { append(UInt8((value >> UInt64(shift)) & 0xFF)) }
    }

    fileprivate mutating func appendKey(_ key: String, utf16: Bool, boundary: Bool = false) {
        if boundary {
            let length = utf16 ? key.utf16.count : key.utf8.count
            append(contentsOf: [UInt8(length >> 8), UInt8(length & 0xFF)])
        }
        append(utf16 ? Data(key.utf16LittleEndianBytes) : Data(key.utf8))
        append(0)
        if utf16 { append(0) }
    }
}
