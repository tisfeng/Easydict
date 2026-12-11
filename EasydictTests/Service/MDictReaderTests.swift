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

    // MARK: - Header attribute extraction

    @Test("Extract attribute from XML-like header text")
    func testExtractAttribute() {
        let header = """
        <Dictionary GeneratedByEngineVersion="2.0" Format="Html" \
        KeyCaseSensitive="No" Encoding="utf-8" Title="Test Dict" />
        """
        #expect(MDictReader.extractAttribute("Format", from: header) == "Html")
        #expect(MDictReader.extractAttribute("Title", from: header) == "Test Dict")
        #expect(MDictReader.extractAttribute("KeyCaseSensitive", from: header) == "No")
        #expect(MDictReader.extractAttribute("Missing", from: header) == nil)
    }

    @Test("Encrypted header value supports legacy strings")
    func testParseEncryptedValue() {
        #expect(MDictReader.parseEncryptedValue("0") == 0)
        #expect(MDictReader.parseEncryptedValue("No") == 0)
        #expect(MDictReader.parseEncryptedValue("2") == 2)
        #expect(MDictReader.parseEncryptedValue("Yes") == 1)
    }

    // MARK: - Compact stylesheet

    @Test("StyleSheet attribute parses number and tag triples")
    func testParseStyleSheetTriples() {
        let raw = "1\n&lt;b&gt;\n&lt;/b&gt;\n2\n&lt;/br&gt;\n\n3\n&lt;font color=gray&gt;\n&lt;/font&gt;\n"

        let styleSheet = MDictReader.parseStyleSheet(raw)

        #expect(styleSheet["1"] == MDictStyleTagPair(open: "<b>", close: "</b>"))
        // An empty third line is a valid empty closing tag, not a missing entry.
        #expect(styleSheet["2"] == MDictStyleTagPair(open: "</br>", close: ""))
        #expect(styleSheet["3"] == MDictStyleTagPair(open: "<font color=gray>", close: "</font>"))
        #expect(styleSheet.count == 3)
    }

    @Test("StyleSheet attribute keeps blank opening and closing tags")
    func testParseStyleSheetBlankTags() {
        // A style whose opening and closing tags are both blank expands to nothing.
        let styleSheet = MDictReader.parseStyleSheet("12\n\n\n13\n&lt;com&gt;\n&lt;/com&gt;\n")

        #expect(styleSheet["12"] == MDictStyleTagPair(open: "", close: ""))
        #expect(styleSheet["13"] == MDictStyleTagPair(open: "<com>", close: "</com>"))
        #expect(styleSheet.count == 2)
    }

    @Test("StyleSheet attribute is empty for non-compact dictionaries")
    func testParseStyleSheetMissing() {
        #expect(MDictReader.parseStyleSheet(nil).isEmpty)
        #expect(MDictReader.parseStyleSheet("").isEmpty)
    }

    @Test("Header entities unescape without double decoding")
    func testUnescapeXMLAttribute() {
        #expect(MDictReader.unescapeXMLAttribute("&lt;b style=&quot;x&quot;&gt;") == "<b style=\"x\">")
        #expect(MDictReader.unescapeXMLAttribute("&amp;nbsp;") == "&nbsp;")
        #expect(MDictReader.unescapeXMLAttribute("plain") == "plain")
    }

    @Test("Resource text decoder uses preferred header encoding")
    func testDecodeResourceTextUsesPreferredEncoding() throws {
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
        let words = ["hello", "apple", "good", "test", "dictionary"]
        let definitions = try words.compactMap { try reader.lookup($0) }

        #expect(!definitions.isEmpty)
        #expect(definitions.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        guard let resourceKey = definitions.compactMap(Self.firstResourceKey(in:)).first else {
            Issue.record("Expected at least one local resource reference")
            return
        }

        let dictionary = try MDictDictionary(mdxURL: mdxURL, mddURLs: [mddURL])
        let resource = try dictionary.lookupResource(resourceKey)
        #expect(resource?.isEmpty == false)
    }

    @Test("MDict lookup follows keyword link records")
    func testLookupFollowsKeywordLinkRecords() throws {
        let mdxURL = try Self.makeTemporaryMDX(records: [
            "book": "<div>book definition</div>",
            "books": "@@@LINK=book",
        ])
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(try dictionary.lookup("books") == "<div>book definition</div>")
    }

    @Test("MDict lookup resolves keyword link records among duplicate keys")
    func testLookupResolvesKeywordLinksAmongDuplicateKeys() throws {
        let mdxURL = try Self.makeTemporaryMDX(records: [
            ("book", "<div>book definition</div>"),
            ("books", "@@@LINK=book"),
            ("books", "<div>books variant</div>"),
        ])
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(
            try dictionary.lookup("books")
                == "<div>book definition</div>\n<div>books variant</div>"
        )
    }

    @Test("MDict keyword link targets do not use fuzzy fallback")
    func testKeywordLinkTargetsDoNotUseFuzzyFallback() throws {
        let mdxURL = try Self.makeTemporaryMDX(records: [
            "alias": "@@@LINK=boook",
            "book": "<div>book definition</div>",
        ])
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(try dictionary.lookup("alias") == "@@@LINK=boook")
    }

    @Test("MDict keyword link marker trims target word")
    func testLinkedKeywordTrimsTargetWord() {
        #expect(MDictDictionary.linkedKeyword(in: "\n@@@LINK=heads-up\n") == "heads-up")
        #expect(MDictDictionary.linkedKeyword(in: "@@@LINK=  book  ") == "book")
        #expect(MDictDictionary.linkedKeyword(in: "<div>book</div>") == nil)
    }

    @Test("Compact dictionary expands placeholders using the stylesheet")
    func testCompactPlaceholdersExpanded() throws {
        let mdxURL = try Self.makeTemporaryMDX(
            orderedRecords: [
                (key: "mighty", value: "`1`mighty`2``2`\n`3`[maiti] `4`-2`2``2`"),
            ],
            extraHeaderAttributes: Self.compactHeaderAttributes
        )
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(
            try dictionary.lookup("mighty")
                == "<b>mighty</b></br></br>\n<font color=dodgerblue>[maiti] </font>"
                + "<font color=gray>-2</font></br></br>"
        )
    }

    @Test("Compact placeholders keep unknown numbers verbatim")
    func testCompactPlaceholdersKeepUnknownNumbers() throws {
        let mdxURL = try Self.makeTemporaryMDX(
            orderedRecords: [
                (key: "word", value: "prefix `9`body`1` styled"),
            ],
            extraHeaderAttributes: Self.compactHeaderAttributes
        )
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        // `9` is absent from the stylesheet so it stays as literal text, while the
        // `1` marker wraps everything after it.
        #expect(try dictionary.lookup("word") == "prefix `9`body<b> styled</b>")
    }

    @Test("Compact placeholder with blank tags expands to nothing")
    func testCompactPlaceholdersBlankTags() throws {
        let mdxURL = try Self.makeTemporaryMDX(
            orderedRecords: [(key: "word", value: "`2``2`body")],
            extraHeaderAttributes: Self.blankStyleHeaderAttributes
        )
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(try dictionary.lookup("word") == "body")
    }

    @Test("Non-compact dictionary leaves backtick markers untouched")
    func testNonCompactDictionaryKeepsMarkers() throws {
        let mdxURL = try Self.makeTemporaryMDX(records: ["word": "`1`body`1`"])
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(try dictionary.lookup("word") == "`1`body`1`")
    }

    @Test("Compact styles do not leak across records of one entry")
    func testCompactPlaceholdersDoNotLeakAcrossRecords() throws {
        // Two records under one key are joined with a newline before rendering. A
        // marker left open at the end of the first record must not wrap the text of
        // the record that follows it.
        let mdxURL = try Self.makeTemporaryMDX(
            orderedRecords: [
                (key: "word", value: "`1`first"),
                (key: "word", value: "plain"),
            ],
            extraHeaderAttributes: Self.compactHeaderAttributes
        )
        defer { try? FileManager.default.removeItem(at: mdxURL) }

        let dictionary = try MDictDictionary(mdxURL: mdxURL)

        #expect(try dictionary.lookup("word") == "<b>first</b>\nplain")
    }

    // MARK: - Sidecar resources

    @Test("External stylesheet and script fall back to the MDX directory")
    func testSidecarResourcesInlined() throws {
        let css = "body{color:red}"
        let script = "var sidecar=1;"
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("word", #"<link rel="stylesheet" href="style.css"><script src="entry.js"></script>"#),
            ],
            files: ["style.css": css, "entry.js": script]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("<style>\(css)</style>"))
        #expect(html.contains(script))
        #expect(!html.contains("<link"))
        #expect(!html.contains("<script src"))
    }

    @Test("Sidecar lookup keeps MDD resources as the first choice")
    func testSidecarResourcePrefersMDD() throws {
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="style.css">"#)],
            files: ["style.css": "body{color:sidecar}"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        // Same key inside an MDD archive must win over the sidecar file.
        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: ["style.css": "body{color:mdd}"]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("body{color:mdd}"))
        #expect(!html.contains("body{color:sidecar}"))
    }

    @Test("Sidecar lookup rejects paths outside the MDX directory")
    func testSidecarRejectsEscapingPaths() throws {
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("parent", #"<link rel="stylesheet" href="../leak/secret.css">"#),
                ("absolute", #"<link rel="stylesheet" href="/etc/hosts">"#),
                ("dotted", #"<link rel="stylesheet" href="sub/../../leak/secret.css">"#),
                ("symlink", #"<link rel="stylesheet" href="link.css">"#),
            ],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        // Fixture: secret.css lives outside the dictionary directory and link.css
        // is a symlink from inside it, so both escapes must be rejected.
        let outside = fixture.container.appendingPathComponent("leak")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secretCSS = "body{color:leaked}"
        try secretCSS.write(
            to: outside.appendingPathComponent("secret.css"),
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("link.css"),
            withDestinationURL: outside.appendingPathComponent("secret.css")
        )

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)

        for word in ["parent", "absolute", "dotted", "symlink"] {
            let html = try #require(try dictionary.lookup(word))
            #expect(!html.contains("leaked"), "\(word) must not read files outside the MDX directory")
        }
    }

    @Test("Sidecar reads reject file types a dictionary has no use for")
    func testSidecarRejectsUnexpectedExtensions() throws {
        // The MDX directory is user-controlled: an untrusted dictionary downloaded into
        // Downloads sits beside unrelated files. Without an extension allowlist, an
        // entry could name `url(secret.txt)`, have the bytes embedded as a data URI, and
        // read them back from its own inline script.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<img src="secret.txt"><img src=".env"><img src="id_rsa">"#)],
            files: [
                "secret.txt": "TOP_SECRET_CONTENT",
                ".env": "API_KEY=SECRET_ENV_VALUE",
                "id_rsa": "PRIVATE_KEY_MATERIAL",
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("TOP_SECRET_CONTENT"))
        #expect(!html.contains("SECRET_ENV_VALUE"))
        #expect(!html.contains("PRIVATE_KEY_MATERIAL"))
        // The references stay unresolved rather than being silently rewritten.
        #expect(html.contains("secret.txt"))
    }

    @Test("Sidecar reads still allow dictionary asset types")
    func testSidecarAllowsAssetExtensions() throws {
        // The allowlist must not block legitimate assets: images, audio, fonts, and
        // stylesheets all continue to inline from beside the MDX.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<img src="pic.png"><audio src="clip.mp3"></audio>"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        try Data("PNGDATA".utf8).write(to: fixture.root.appendingPathComponent("pic.png"))
        try Data("MP3DATA".utf8).write(to: fixture.root.appendingPathComponent("clip.mp3"))

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/png;base64,"))
        #expect(html.contains("data:audio/mpeg;base64,"))
    }

    @Test("Sidecar stylesheet is inlined once when the file matches the MDX base name")
    func testSidecarStylesheetNotDuplicatedByBaseNameFallback() throws {
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="Fixture.css">"#)],
            files: ["Fixture.css": "body{color:dup}"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        let occurrences = html.components(separatedBy: "body{color:dup}").count - 1
        #expect(occurrences == 1)
    }

    @Test("Sidecar base-name fallback stays available on later lookups")
    func testSidecarBaseNameFallbackIsNotDisabledByEarlierEntry() throws {
        // One entry references the stylesheet through `<link>`; another does not. The
        // fallback decision belongs to a single lookup, so an entry that carries the
        // link must not disable the fallback for every entry looked up afterwards.
        let css = "body{color:fallback}"
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("linked", #"<link rel="stylesheet" href="Fixture.css">"#),
                ("plain", "<div>plain</div>"),
            ],
            files: ["Fixture.css": css]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)

        let linkedHTML = try #require(try dictionary.lookup("linked"))
        #expect(linkedHTML.components(separatedBy: css).count - 1 == 1)

        let plainHTML = try #require(try dictionary.lookup("plain"))
        #expect(
            plainHTML.contains(css),
            "the base-name fallback must still inject the stylesheet"
        )
        #expect(plainHTML.components(separatedBy: css).count - 1 == 1)
    }

    @Test("Sidecar image and audio are inlined through data URIs")
    func testSidecarBinaryResourcesInlined() throws {
        // The rendered page has no base URL and a CSP that only allows `data:` and
        // `blob:`, so a binary resource that lives beside the MDX must be inlined just
        // like a stylesheet. Both kinds are covered because images resolve before
        // audio and a shared code path must not skip either.
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("word", #"<img src="pic.png"><a href="sound://clip.mp3">x</a>"#),
            ],
            files: [
                "pic.png": "PNGDATA",
                "clip.mp3": "MP3DATA",
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/png;base64,"))
        #expect(html.contains("data:audio/mpeg;base64,"))
        #expect(!html.contains("sound://"))
        #expect(!html.contains(#"src="pic.png""#))
    }

    @Test("Stylesheet url() targets resolve against the stylesheet directory")
    func testSidecarStylesheetResolvesURLsFromItsOwnDirectory() throws {
        // `css/theme.css` referencing `url(flag.png)` must look in `css/`, not in the
        // MDX root. Both the asset and the escape are checked, because the directory
        // adjustment must not weaken the path guard.
        let css = "body{background:url(flag.png)}"
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: ["css/theme.css": css]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let image = "FLAGDATA"
        try image.write(
            to: fixture.root.appendingPathComponent("css/flag.png"),
            atomically: true,
            encoding: .utf8
        )
        // A sibling copy in the MDX root proves the lookup does not fall back to it.
        try "ROOTDATA".write(
            to: fixture.root.appendingPathComponent("flag.png"),
            atomically: true,
            encoding: .utf8
        )

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/png;base64,"))
        #expect(!html.contains("url(flag.png)"))
    }

    @Test("MDD assets resolve relative to the referencing stylesheet")
    func testMDDAssetsResolveFromStylesheetDirectory() throws {
        // A stylesheet at `css/theme.css` referencing `url(icon.png)` means
        // `<base>\css\icon.png` inside the MDD. Querying the bare key would miss it
        // and leave the URL unusable, because the page has no base URL and a CSP that
        // only permits `data:` and `blob:`.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: ["css/theme.css": "body{background:url(icon.png)}"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: [#"css\icon.png"#: "SUBDIRIMAGE"]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/png;base64,"))
        #expect(!html.contains("url(icon.png)"))
    }

    @Test("MDD stylesheet resolves its sibling assets without a disk copy")
    func testMDDStylesheetGetsDirectoryFromKey() throws {
        // The directory belongs to the reference, not to where the bytes came from.
        // When the stylesheet itself comes from the MDD there is no sidecar to probe,
        // so deriving the directory from a sidecar hit would leave it empty and miss
        // every packaged sibling asset.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: [
            #"css\theme.css"#: "body{background:url(icon.png)}",
            #"css\icon.png"#: "PACKEDIMAGE",
        ]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/png;base64,"))
    }

    @Test("Dotted segments in a stylesheet url() resolve against the archive root")
    func testDottedSegmentsResolveInMDD() throws {
        // A stylesheet at `css/theme.css` referencing `url(../images/icon.png)` means
        // `\images\icon.png`, and `url(./icon.png)` means `\css\icon.png`. The archive
        // compares keys exactly, so the dotted path has to be standardized before the
        // lookup; otherwise both references stay relative and the nil-base page with its
        // `data:`/`blob:`-only CSP cannot load them.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: [
            #"css\theme.css"#: "a{background:url(../images/icon.png)}b{background:url(./local.png)}",
            #"images\icon.png"#: "PARENTDIRIMAGE",
            #"css\local.png"#: "SAMEDIRIMAGE",
        ]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("url(../images/icon.png)"))
        #expect(!html.contains("url(./local.png)"))
        #expect(html.components(separatedBy: "data:image/png;base64,").count == 3)
    }

    @Test("A dotted path cannot climb above the archive root")
    func testDottedPathCannotEscapeArchiveRoot() throws {
        // Standardizing `..` must not turn into a way to reach outside: a path that
        // climbs past the root has no archive equivalent and resolves to nothing.
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: [
            #"css\theme.css"#: "a{background:url(../../../outside.png)}",
        ]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("data:image/png;base64,"))
        #expect(html.contains("outside.png"))
    }

    @Test("Stylesheet url() escape from a subdirectory is rejected")
    func testSidecarStylesheetRejectsEscapingURL() throws {
        let css = "body{background:url(../../secret.png)}"
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<link rel="stylesheet" href="css/theme.css">"#)],
            files: ["css/theme.css": css]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let outside = fixture.container.appendingPathComponent("secret.png")
        try "LEAKED".write(to: outside, atomically: true, encoding: .utf8)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("data:image/png;base64,"))
    }

    @Test("MDD stylesheet does not suppress the sidecar base-name fallback")
    func testMDDStylesheetKeepsBaseNameFallback() throws {
        // An MDD record and the base-name sidecar share the key. The first lookup
        // caches the MDD stylesheet; the cache-hit path must not fabricate a sidecar
        // reference, or the base-name fallback would be suppressed from then on and
        // identical queries would render differently once the cache warms.
        let sidecarCSS = "body{color:sidecar}"
        let fixture = try Self.makeSidecarFixture(
            entries: [("linked", #"<link rel="stylesheet" href="Fixture.css">"#)],
            files: ["Fixture.css": sidecarCSS]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: ["Fixture.css": "body{color:mdd}"]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])

        // Warm the stylesheet cache from the MDD.
        let first = try #require(try dictionary.lookup("linked"))
        #expect(first.contains("body{color:mdd}"))

        // A second identical lookup must not start suppressing the sidecar fallback.
        let second = try #require(try dictionary.lookup("linked"))
        #expect(second.contains("body{color:mdd}"))
        #expect(second.contains(sidecarCSS))
    }

    @Test("Video resources use the media allowance, not the small one")
    func testVideoUsesMediaBudget() throws {
        // `mimeType(for:)` must map video extensions, otherwise `<video src>` falls into
        // `application/octet-stream` and is charged to the 512 KB `other` pool.
        let clip = String(repeating: "V", count: 600 * 1024)
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<video src="clip.mp4"></video>"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: ["clip.mp4": clip]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:video/mp4;base64,"))
    }

    @Test("Fonts keep a large enough allowance to stay inlined")
    func testFontUsesItsOwnBudget() throws {
        // A webfont used to fit the former shared 1.5 MB allowance. Charging fonts to
        // `other` would cap them at 512 KB and drop fonts that previously loaded.
        let font = String(repeating: "F", count: 700 * 1024)
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<style>@font-face{src:url(f.woff2)}</style>"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: ["f.woff2": font]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:font/woff2;base64,"))
    }

    @Test("Same resource key in two directories reads its own sibling")
    func testResourceCacheKeyIncludesStylesheetDirectory() throws {
        // Two stylesheets in different directories both reference `url(icon.png)` and
        // mean different files. With a bare-key cache the second lookup would receive
        // the first directory's data URI.
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("alpha", #"<link rel="stylesheet" href="a/theme.css">"#),
                ("beta", #"<link rel="stylesheet" href="b/theme.css">"#),
            ],
            files: [
                "a/theme.css": "body{background:url(icon.png)}",
                "b/theme.css": "body{background:url(icon.png)}",
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let aPNG = try Self.makeTinyPNGBytePattern(marker: "A")
        let bPNG = try Self.makeTinyPNGBytePattern(marker: "B")
        try aPNG.write(to: fixture.root.appendingPathComponent("a/icon.png"))
        try bPNG.write(to: fixture.root.appendingPathComponent("b/icon.png"))

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        let alpha = try #require(try dictionary.lookup("alpha"))
        let beta = try #require(try dictionary.lookup("beta"))

        let alphaURI = try #require(Self.firstDataURI(in: alpha))
        let betaURI = try #require(Self.firstDataURI(in: beta))
        #expect(alphaURI != betaURI)
    }

    @Test("A miss in one directory does not skip the same key in another")
    func testResourceCacheMissIsScopedToDirectory() throws {
        // `a/theme.css` references a missing icon; `b/theme.css` references a real one.
        // Sharing the negative cache would leave the second stylesheet unresolved.
        let fixture = try Self.makeSidecarFixture(
            entries: [
                ("alpha", #"<link rel="stylesheet" href="a/theme.css">"#),
                ("beta", #"<link rel="stylesheet" href="b/theme.css">"#),
            ],
            files: [
                "a/theme.css": "body{background:url(icon.png)}",
                "b/theme.css": "body{background:url(icon.png)}",
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        try Self.makeTinyPNGBytePattern(marker: "B")
            .write(to: fixture.root.appendingPathComponent("b/icon.png"))

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL)
        _ = try #require(try dictionary.lookup("alpha"))
        let beta = try #require(try dictionary.lookup("beta"))

        #expect(beta.contains("data:image/png;base64,"))
    }

    @Test("BMP and ICO images use the image budget")
    func testBitmapAndIconUseImageBudget() throws {
        // Unmapped, these fall through to `application/octet-stream`, land in the
        // 512 KiB `other` pool, and stop inlining when they exceed it. 480 KiB keeps
        // both base64 expansions inside the 1.5 MiB image pool while still exceeding
        // the `other` pool on its own.
        let payload = String(repeating: "B", count: 480 * 1024)
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", #"<img src="logo.bmp"><img src="fav.ico">"#)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        try Self.makeTemporaryMDD(records: ["logo.bmp": payload, "fav.ico": payload]).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(html.contains("data:image/bmp;base64,"))
        #expect(html.contains("data:image/x-icon;base64,"))
    }

    // MARK: - Data URI budgets

    @Test("Audio anchors stay playable when one image is repeated many times")
    func testRepeatedImagesDoNotStarveAudio() throws {
        // Mirrors LDOCE6: every audio anchor carries the same speaker icon, and icons
        // are resolved before `sound://` links. A shared budget let the repeated icon
        // consume the whole allowance and left anchors with raw `sound://` hrefs that
        // WebKit cannot play. 90 anchors stay under the per-lookup reference cap, and
        // the 40 KB icon repeated 90 times blows the old shared budget while the audio
        // still fits once the pools are separate. This is the LDOCE6 shape.
        let anchorCount = 90
        let icon = String(repeating: "A", count: 40 * 1024)
        let audio = String(repeating: "B", count: 4 * 1024)

        let anchors = (0 ..< anchorCount)
            .map { #"<a href="sound://audio\#($0).mp3"><img src="spkr.png"></a>"# }
            .joined()
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", anchors)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        var records = ["spkr.png": icon]
        for index in 0 ..< anchorCount {
            records["audio\(index).mp3"] = audio
        }
        try Self.makeTemporaryMDD(records: records).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("sound://"), "audio anchors must resolve to data URIs")
        #expect(html.components(separatedBy: "data:audio").count - 1 == anchorCount)
    }

    @Test("Image budget does not consume the audio allowance")
    func testImageBudgetIsSeparateFromAudio() throws {
        // Enough images to exceed the image allowance on their own; audio must still
        // resolve because each media kind holds its own budget.
        let perKindLimit = 40
        let anchors = (0 ..< perKindLimit)
            .map { index in
                #"<img src="pic\#(index).png"><a href="sound://audio\#(index).mp3">x</a>"#
            }
            .joined()
        let fixture = try Self.makeSidecarFixture(
            entries: [("word", anchors)],
            files: [:]
        )
        defer { try? FileManager.default.removeItem(at: fixture.container) }

        let mddURL = fixture.root.appendingPathComponent("Fixture.mdd")
        let image = String(repeating: "C", count: 60 * 1024)
        var records: [String: String] = [:]
        for index in 0 ..< perKindLimit {
            records["pic\(index).png"] = image
            records["audio\(index).mp3"] = String(repeating: "D", count: 4 * 1024)
        }
        try Self.makeTemporaryMDD(records: records).write(to: mddURL)

        let dictionary = try MDictDictionary(mdxURL: fixture.mdxURL, mddURLs: [mddURL])
        let html = try #require(try dictionary.lookup("word"))

        #expect(!html.contains("sound://"), "audio must resolve despite heavy image usage")
        #expect(html.components(separatedBy: "data:audio").count - 1 == perKindLimit)
    }

    // MARK: - Decompression

    @Test("Zlib decompression round-trip")
    func testZlibDecompression() throws {
        let original = Data("Hello, MDict decompression test!".utf8)
        let compressed = try zlibCompress(original)

        var block = Data([0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        block.append(compressed)

        let decompressed = try MDictReader.decompressBlock(block, decompressedSize: original.count)
        #expect(decompressed == original)
    }

    @Test("Uncompressed block passthrough")
    func testUncompressedBlock() throws {
        let payload = Data("raw data".utf8)
        var block = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        block.append(payload)

        let result = try MDictReader.decompressBlock(block, decompressedSize: payload.count)
        #expect(result == payload)
    }

    @Test("LZO decompression supports literal stream")
    func testLZOLiteralDecompression() throws {
        let payload = Data("Hello, LZO!".utf8)
        var compressed = Data([UInt8(payload.count + 17)])
        compressed.append(payload)
        compressed.append(Data([0x11, 0x00, 0x00]))

        var block = Data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        block.append(compressed)

        let result = try MDictReader.decompressBlock(block, decompressedSize: payload.count)
        #expect(result == payload)
    }

    @Test("LZO decompression supports short back references")
    func testLZOBackReferenceDecompression() throws {
        let payload = Data("abcabcabc".utf8)
        let compressed = Data([
            0x14, 0x61, 0x62, 0x63,
            0x09, 0x00, 0x63,
            0x09, 0x00, 0x63,
            0x11, 0x00, 0x00,
        ])

        var block = Data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        block.append(compressed)

        let result = try MDictReader.decompressBlock(block, decompressedSize: payload.count)
        #expect(result == payload)
    }

    @Test("Unsupported compression type throws MDictError")
    func testUnsupportedCompression() {
        var block = Data([0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        block.append(Data("data".utf8))

        #expect(throws: MDictError.self) {
            try MDictReader.decompressBlock(block, decompressedSize: 4)
        }
    }

    @Test("Encrypted key block info keeps compression header")
    func testEncryptedKeyBlockInfoKeepsCompressionHeader() {
        var block = Data([0x02, 0x00, 0x00, 0x00, 0xE9, 0x04, 0x8C, 0xE8])
        block.append(Data([0xAA, 0xBB, 0xCC, 0xDD]))

        let decrypted = MDictReader.decryptKeyBlockInfo(block)
        #expect(decrypted.prefix(8) == block.prefix(8))
    }

    @Test("RIPEMD-128 matches standard test vectors")
    func testRIPEMD128Digest() {
        #expect(hex(MDictReader.ripemd128Digest(Data())) == "cdf26213a150dc3ecb610f18f6b38b46")
        #expect(hex(MDictReader.ripemd128Digest(Data("a".utf8))) == "86be7afa339d0fc7cfc785e72f578d33")
        #expect(hex(MDictReader.ripemd128Digest(Data("abc".utf8))) == "c14a12199c66e4ba84636b0f69144c77")
    }

    @Test("Search index finds prefix substring and fuzzy candidates")
    func testSearchIndexCandidates() {
        let entries = ["apple", "application", "pineapple", "banana"].enumerated().map {
            MDictKeyEntry(word: $0.element, recordOffset: UInt64($0.offset), globalIndex: $0.offset)
        }
        let index = MDictSearchIndex(entries: entries, caseSensitive: false)

        #expect(Array(index.candidates(for: "app", limit: 3).prefix(2)) == ["apple", "application"])
        #expect(index.candidates(for: "eap", limit: 3).first == "pineapple")
        #expect(index.candidates(for: "applf", limit: 3).contains("apple"))
    }

    @Test("Inflection candidates include common base forms")
    func testInflectionCandidates() {
        #expect(MDictInflection.candidates(for: "studies").contains("study"))
        #expect(MDictInflection.candidates(for: "running").contains("run"))
        #expect(MDictInflection.candidates(for: "larger").contains("large"))
    }

    @Test("Truncated MDX throws instead of crashing")
    func testTruncatedMDXThrows() throws {
        let header = """
        <Dictionary GeneratedByEngineVersion="2.0" Format="Html" Encoding="utf-8" />
        """
        let headerData = Data(header.utf16LittleEndianBytes)
        var data = Data([
            UInt8((headerData.count >> 24) & 0xFF),
            UInt8((headerData.count >> 16) & 0xFF),
            UInt8((headerData.count >> 8) & 0xFF),
            UInt8(headerData.count & 0xFF),
        ])
        data.append(headerData)
        data.append(Data([0x00, 0x00, 0x00, 0x00]))
        data.append(Data([0x00, 0x01]))

        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mdx")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: MDictError.self) {
            try MDictReader(url: url)
        }
    }

    // MARK: - Binary reading

    @Test("ReadUInt32BE interprets big-endian bytes correctly")
    func testReadUInt32BE() {
        let data = Data([0x00, 0x01, 0x00, 0x00])
        #expect(MDictReader.readUInt32BE(data, at: 0) == 0x0001_0000)
    }

    @Test("ReadUInt64BE interprets big-endian bytes correctly")
    func testReadUInt64BE() {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
        #expect(MDictReader.readUInt64BE(data, at: 0) == 0x0000_0000_0001_0000)
    }

    @Test("findNullTerminator locates single-byte null")
    func testFindNullTerminatorSingleByte() {
        let data = Data([0x41, 0x42, 0x00, 0x43])
        #expect(MDictReader.findNullTerminator(data, from: 0, terminatorSize: 1) == 2)
    }

    @Test("findNullTerminator locates double-byte null for UTF-16")
    func testFindNullTerminatorDoubleByte() {
        let data = Data([0x41, 0x00, 0x42, 0x00, 0x00, 0x00])
        #expect(MDictReader.findNullTerminator(data, from: 0, terminatorSize: 2) == 4)
    }

    // MARK: Private

    /// Header attributes with a style whose opening and closing tags are both blank.
    private static let blankStyleHeaderAttributes = " "
        + #"Compact="Yes" Compat="Yes" "#
        + "StyleSheet=\"2" + "\n\n\n" + "\""

    /// Header attributes for a `Compact` dictionary with four style triples.
    /// Style `2` has an empty closing tag, matching real-world MDX headers.
    private static let compactHeaderAttributes = " "
        + #"Compact="Yes" Compat="Yes" "#
        + "StyleSheet=\"1" + "\n" + "&lt;b&gt;" + "\n" + "&lt;/b&gt;" + "\n"
        + "2" + "\n" + "&lt;/br&gt;" + "\n\n"
        + "3" + "\n" + "&lt;font color=dodgerblue&gt;" + "\n" + "&lt;/font&gt;" + "\n"
        + "4" + "\n" + "&lt;font color=gray&gt;" + "\n" + "&lt;/font&gt;" + "\n"
        + "\""

    private static var externalDictionaryURLs: (mdx: URL, mdd: URL)? {
        let environment = ProcessInfo.processInfo.environment
        guard let mdxPath = environment["EASYDICT_MDICT_INTEGRATION_MDX"], !mdxPath.isEmpty,
              let mddPath = environment["EASYDICT_MDICT_INTEGRATION_MDD"], !mddPath.isEmpty
        else { return nil }

        return (URL(fileURLWithPath: mdxPath), URL(fileURLWithPath: mddPath))
    }

    private static func firstResourceKey(in html: String) -> String? {
        let patterns = [
            #"(?i)(?:src|href|poster)\s*=\s*["']([^"']+\.(?:css|js|png|jpg|jpeg|gif|svg|webp|mp3|wav|ogg))["']"#,
            #"(?i)sound://([^"'\s)<>]+)"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                      in: html,
                      range: NSRange(html.startIndex..., in: html)
                  ),
                  let range = Range(match.range(at: 1), in: html)
            else { continue }
            let key = String(html[range])
            let lowercased = key.lowercased()
            guard !lowercased.hasPrefix("http://"),
                  !lowercased.hasPrefix("https://"),
                  !lowercased.hasPrefix("data:"),
                  !lowercased.hasPrefix("#")
            else { continue }
            return key
        }
        return nil
    }

    private static func makeTemporaryMDX(records: [String: String]) throws -> URL {
        let orderedRecords = records.map { (key: $0.key, value: $0.value) }
            .sorted { $0.key < $1.key }
        return try makeTemporaryMDX(orderedRecords: orderedRecords)
    }

    /// Builds an MDX plus sidecar files inside one temporary directory.
    ///
    /// Returns the MDX directory (`root`) and its parent (`container`) so tests can
    /// place escaping fixtures outside the dictionary directory.
    /// Builds a tiny valid PNG whose pixel payload carries `marker`, so two images can
    /// be told apart by their encoded bytes.
    private static func makeTinyPNGBytePattern(marker: String) throws -> Data {
        let markerByte = marker.utf8.first ?? 0x41
        // 1x1 grayscale PNG is overkill here; a 2-byte signature plus the marker is
        // enough because the test only compares encoded bytes, not decodes them.
        return Data([0x89, 0x50, 0x4E, 0x47, markerByte, markerByte, markerByte, markerByte])
    }

    /// Returns the first `data:` URI in `html`, ignoring its MIME type and payload.
    private static func firstDataURI(in html: String) -> String? {
        guard let range = html.range(of: "data:") else { return nil }
        let rest = html[range.lowerBound...]
        guard let end = rest.firstIndex(where: { $0 == ")" || $0 == "\"" || $0 == "'" }) else {
            return String(rest)
        }
        return String(rest[..<end])
    }

    private static func makeSidecarFixture(
        entries: [(String, String)],
        files: [String: String]
    ) throws
        -> (container: URL, root: URL, mdxURL: URL) {
        let container = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        let root = container.appendingPathComponent("Fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        for (name, contents) in files {
            let fileURL = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: fileURL, atomically: true, encoding: .utf8)
        }

        let mdxURL = root.appendingPathComponent("Fixture.mdx")
        try FileManager.default.moveItem(
            at: try makeTemporaryMDX(records: entries),
            to: mdxURL
        )
        return (container, root, mdxURL)
    }

    /// Builds an MDD archive with `Encrypted="0"` so no key decryption is needed.
    private static func makeTemporaryMDD(records: [String: String]) throws -> Data {
        let ordered = records.map { (key: $0.key, value: $0.value) }.sorted { $0.key < $1.key }
        let header = """
        <Library_Data GeneratedByEngineVersion="2.0" Format="" KeyCaseSensitive="No" \
        Encoding="utf-8" Encrypted="0" Title="Fixture" />
        """
        let headerData = Data(header.utf16LittleEndianBytes)

        var data = Data()
        data.appendUInt32BE(UInt32(headerData.count))
        data.append(headerData)
        data.append(Data([0x00, 0x00, 0x00, 0x00]))

        var keyBlock = Data()
        var recordBlock = Data()
        for record in ordered {
            keyBlock.appendUInt64BE(UInt64(recordBlock.count))
            keyBlock.append(Data(("\\" + record.key).utf8))
            keyBlock.append(0)
            recordBlock.append(Data(record.value.utf8))
        }

        let keyBlockBytes = uncompressedBlock(keyBlock)
        var keyInfo = Data()
        keyInfo.appendUInt64BE(UInt64(ordered.count))
        keyInfo.appendBoundary("\\" + ordered[0].key)
        keyInfo.appendBoundary("\\" + ordered[ordered.count - 1].key)
        keyInfo.appendUInt64BE(UInt64(keyBlockBytes.count))
        keyInfo.appendUInt64BE(UInt64(keyBlock.count))
        let keyInfoBytes = uncompressedBlock(keyInfo)

        data.appendUInt64BE(1)
        data.appendUInt64BE(UInt64(ordered.count))
        data.appendUInt64BE(UInt64(keyInfo.count))
        data.appendUInt64BE(UInt64(keyInfoBytes.count))
        data.appendUInt64BE(UInt64(keyBlockBytes.count))
        data.append(Data([0x00, 0x00, 0x00, 0x00]))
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

    private static func makeTemporaryMDX(records: [(String, String)]) throws -> URL {
        let indexedRecords: [(offset: Int, key: String, value: String)] = records.enumerated()
            .map { record in
                (offset: record.offset, key: record.element.0, value: record.element.1)
            }
        let sortedRecords = indexedRecords.sorted { first, second in
            if first.key == second.key {
                return first.offset < second.offset
            }
            return first.key < second.key
        }
        let orderedRecords: [(key: String, value: String)] = sortedRecords.map { record in
            (key: record.key, value: record.value)
        }
        return try makeTemporaryMDX(orderedRecords: orderedRecords)
    }

    private static func makeTemporaryMDX(
        orderedRecords: [(key: String, value: String)]
    ) throws
        -> URL {
        try makeTemporaryMDX(
            orderedRecords: orderedRecords,
            extraHeaderAttributes: ""
        )
    }

    private static func makeTemporaryMDX(
        orderedRecords: [(key: String, value: String)],
        extraHeaderAttributes: String
    ) throws
        -> URL {
        let header = """
        <Dictionary GeneratedByEngineVersion="2.0" Format="Html" \
        KeyCaseSensitive="No" Encoding="utf-8" Title="Test Dict"\(extraHeaderAttributes) />
        """
        let headerData = Data(header.utf16LittleEndianBytes)
        var data = Data()
        data.appendUInt32BE(UInt32(headerData.count))
        data.append(headerData)
        data.append(Data([0x00, 0x00, 0x00, 0x00]))

        var keyBlock = Data()
        var recordBlock = Data()
        for record in orderedRecords {
            keyBlock.appendUInt64BE(UInt64(recordBlock.count))
            keyBlock.append(Data(record.key.utf8))
            keyBlock.append(0)
            recordBlock.append(Data(record.value.utf8))
        }

        let keyBlockBytes = uncompressedBlock(keyBlock)
        var keyInfo = Data()
        keyInfo.appendUInt64BE(UInt64(orderedRecords.count))
        keyInfo.appendBoundary(orderedRecords[0].key)
        keyInfo.appendBoundary(orderedRecords[orderedRecords.count - 1].key)
        keyInfo.appendUInt64BE(UInt64(keyBlockBytes.count))
        keyInfo.appendUInt64BE(UInt64(keyBlock.count))
        let keyInfoBytes = uncompressedBlock(keyInfo)

        data.appendUInt64BE(1)
        data.appendUInt64BE(UInt64(orderedRecords.count))
        data.appendUInt64BE(UInt64(keyInfo.count))
        data.appendUInt64BE(UInt64(keyInfoBytes.count))
        data.appendUInt64BE(UInt64(keyBlockBytes.count))
        data.append(Data([0x00, 0x00, 0x00, 0x00]))
        data.append(keyInfoBytes)
        data.append(keyBlockBytes)

        let recordBlockBytes = uncompressedBlock(recordBlock)
        data.appendUInt64BE(1)
        data.appendUInt64BE(UInt64(orderedRecords.count))
        data.appendUInt64BE(16)
        data.appendUInt64BE(UInt64(recordBlockBytes.count))
        data.appendUInt64BE(UInt64(recordBlockBytes.count))
        data.appendUInt64BE(UInt64(recordBlock.count))
        data.append(recordBlockBytes)

        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mdx")
        try data.write(to: url)
        return url
    }

    private static func uncompressedBlock(_ payload: Data) -> Data {
        var data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        data.append(payload)
        return data
    }

    private func zlibCompress(_ source: Data) throws -> Data {
        var outputSize = compressBound(uLong(source.count))
        var output = Data(count: Int(outputSize))
        let status = source.withUnsafeBytes { sourceBytes in
            output.withUnsafeMutableBytes { outputBytes in
                compress2(
                    outputBytes.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    &outputSize,
                    sourceBytes.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    uLong(source.count),
                    Z_DEFAULT_COMPRESSION
                )
            }
        }
        guard status == Z_OK else { throw MDictError.decompressionFailed }
        output.count = Int(outputSize)
        return output
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension String {
    fileprivate var utf16LittleEndianBytes: [UInt8] {
        utf16.flatMap { unit in
            [UInt8(unit & 0xFF), UInt8(unit >> 8)]
        }
    }
}

extension Data {
    fileprivate mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    fileprivate mutating func appendUInt64BE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    fileprivate mutating func appendBoundary(_ key: String) {
        append(UInt8((key.utf8.count >> 8) & 0xFF))
        append(UInt8(key.utf8.count & 0xFF))
        append(Data(key.utf8))
        append(0)
    }
}
