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

    static func withDictionary(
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

    static func dictionaryData(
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
        // MDD keys default to UTF-16LE without an Encoding attribute. Resource bytes stay opaque.
        let utf16Keys = isArchive || utf16
        let encoding = isArchive ? "" : #"Encoding="\#(utf16 ? "utf-16" : "utf-8")""#
        var data = headerPrefix(
            header: #"<\#(element) GeneratedByEngineVersion="2.0" Format="Html" "#
                + #"KeyCaseSensitive="No" \#(encoding) Title="Test Dict" \#(attributes) />"#
        )

        var keyBlock = Data(), recordBlock = Data()
        for record in ordered {
            keyBlock.appendUInt64BE(UInt64(recordBlock.count))
            keyBlock.appendKey(record.key, utf16: utf16Keys)
            recordBlock.append(utf16 ? Data(record.value.utf16LittleEndianBytes) : Data(record.value.utf8))
        }

        let keyBlockBytes = uncompressedBlock(keyBlock)
        var keyInfo = Data()
        keyInfo.appendUInt64BE(UInt64(ordered.count))
        keyInfo.appendKey(ordered[0].key, utf16: utf16Keys, boundary: true)
        keyInfo.appendKey(ordered[ordered.count - 1].key, utf16: utf16Keys, boundary: true)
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
        let standalone = try MDictDictionary(mdxURL: mdxURL)
        let dictionary = try MDictDictionary(mdxURL: mdxURL, mddURLs: [mddURL])
        let words = ["hello", "apple", "good", "test", "dictionary"]
        let usedArchive = try words.contains { word in
            guard let html = try dictionary.lookup(word), !html.isEmpty else { return false }
            return try standalone.lookup(word) != html
        }
        #expect(usedArchive, "At least one sample entry should load a resource from the MDD.")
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
