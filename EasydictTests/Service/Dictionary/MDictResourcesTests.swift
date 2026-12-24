//
//  MDictResourcesTests.swift
//  EasydictTests
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("MDict resources", .tags(.unit))
struct MDictResourcesTests {
    @Test("Resource grants follow the volume’s case sensitivity for files and directories")
    func resourceCaseSensitivity() throws {
        let html = #"<link rel="stylesheet" href="theme.css"><img src="assets/logo.png">"#
        let files = ["Theme.css": ".selected{}", "Assets/logo.png": "logo"]
        try MDictReaderTests.withDictionary([("word", html)], files: files) { mdx, _ in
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
                #expect(result == #"<img src="assets/logo.png">"#)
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

        let content = #"<script src="run.js"></script>"#
            + #"<img src="assets/logo.png"><img src="assets2/photo.jpg"><img src="other.png">"#
        let html = #"<link rel="stylesheet" href="theme.css">"# + content
        let files = [
            "theme.css": ".selected{}", "run.js": "run()", "Fixture.css": ".base{}",
            "assets/logo.png": "logo", "assets2/photo.jpg": "photo", "other.png": "other",
        ]
        try MDictReaderTests.withDictionary([("word", html)], files: files) { mdx, _ in
            let root = mdx.deletingLastPathComponent()
            let actual = try MDictDictionary(mdxURL: mdx).lookup("word")
            #expect(actual == "<style>.base{}</style>" + content)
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
        try MDictReaderTests.withDictionary([("word", html)], files: ["logo.png": "logo", "x.txt": "text"]) { mdx, _ in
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
            #expect(actual == html.replacingOccurrences(of: #"<link rel="stylesheet" href="large.css">"#, with: ""))
        }
    }

    @Test("External UTF-8 and BOM-marked files keep their own encoding with a UTF-16 MDX")
    func externalTextEncoding() throws {
        let html = #"<link rel="stylesheet" href="theme.css"><script defer nonce="old" src="run.js"></script>"#
        let files = ["theme.css": "body{color:red;}", "run.js": "play('你好');"]
        try MDictReaderTests.withDictionary([("word", html)], utf16: true, files: files) { mdx, _ in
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
            try MDictReaderTests
                .withDictionary(records, files: ["Fixture.css": ".local{}"], archive: archive) { mdx, mdd in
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
            + #"<img src="%2Fimages%2Ficon.png?v=1#icon"><img src="css/../images/icon.png"><img src="\..\escape.png">"#
        let archive = [
            "/css/theme.css": "a{background:url(/images/icon.png)}b{background:url(./icon.png)}",
            "/images/icon.png": "root", "images/icon.png": "bare", "\\images\\icon.png": "windows",
            "\\css\\images\\icon.png": "wrong", "\\css\\icon.png": "local", "\\..\\escape.png": "outside",
        ]
        try MDictReaderTests.withDictionary([("word", html)], archive: archive) { mdx, mdd in
            let dict = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
            let result = try #require(try dict.lookup("word"))
            #expect(result.contains(#"<img src="\..\escape.png">"#))
            for name in ["root", "bare"] {
                let uri = "data:image/png;base64," + Data(name.utf8).base64EncodedString()
                #expect(result.components(separatedBy: uri).count == 3)
            }
            for name in ["local", "windows"] {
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
        try MDictReaderTests.withDictionary(records, files: files) { mdx, _ in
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
        try MDictReaderTests.withDictionary([("word", link)], files: files, archive: archive) { mdx, mdd in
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
        try MDictReaderTests.withDictionary([("word", link)], archive: archive) { mdx, mdd in
            let part = mdx.deletingPathExtension().appendingPathExtension("1.mdd")
            try MDictReaderTests.dictionaryData([("\\css\\icon.png", "b")], isArchive: true).write(to: part)
            let dictionary = try MDictDictionary(mdxURL: mdx, mddURLs: mdd + [part])
            for _ in 0 ..< 2 {
                let result = try #require(try dictionary.lookup("word"))
                #expect(result.contains("url(data:image/png;base64,Yg==),url(data:image/png;base64,YQ==)"))
            }
        }
    }

    @Test("Every CSS and HTML reference consumes budget on cold and warm lookups without starving sound")
    func resourceCounts() throws {
        let link = #"<link rel="stylesheet" href="theme.css">"#
        let images = String(repeating: #"<img src="icon.png">"#, count: 96)
        let sound = #"<a href="sound://play.mp3">play</a>"#
        let archive = ["theme.css": "p{background:url(icon.png)}", "icon.png": "image", "play.mp3": "sound"]
        try MDictReaderTests
            .withDictionary([("full", link + images + sound), ("light", link)], archive: archive) { mdx, mdd in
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
        try MDictReaderTests.withDictionary([("all", html), ("ico", #"<img src="a.ico">"#)], files: assets) { mdx, _ in
            let access = MDictResourceAccess(mdxURL: mdx, selection: [mdx.deletingLastPathComponent()])
            let dict = try MDictDictionary(mdxURL: mdx, resourceAccess: access)
            let result = try #require(try dict.lookup("all"))
            #expect(result.contains("data:image/bmp;base64,"))
            #expect(result.contains(#"<img src="a.ico">"#))
            #expect(result.contains("data:video/mp4;base64,"))
            #expect(result.contains("data:font/woff2;base64,"))
            #expect(try dict.lookup("ico")?.contains("data:image/x-icon;base64,") == true)
        }
    }

    @Test("A case variant of the same base file is only injected once")
    func baseFileIdentity() throws {
        let link = #"<link rel="stylesheet" href="fixture.css">"#
        try MDictReaderTests.withDictionary([("word", link)], files: ["Fixture.css": ".base{}"]) { url, _ in
            let root = url.deletingLastPathComponent()
            let access = try #require(MDictResourceAccess(mdxURL: url, selection: [root]))
            let dictionary = try MDictDictionary(mdxURL: url, resourceAccess: access)
            for _ in 0 ..< 2 {
                let rendered = try #require(try dictionary.lookup("word"))
                #expect(rendered.components(separatedBy: ".base{}").count == 2)
            }
        }
    }

    @Test("Newly installed resources are retried and budget misses do not shadow archive priority")
    func resourceRetry() throws {
        let full = #"<img src="first.bmp"><img src="second.bmp"><img src="late.png">"#
        let payload = String(repeating: "a", count: 600 * 1024)
        let archive = ["first.bmp": payload, "second.bmp": payload]
        let records = [("full", full), ("light", #"<img src="second.bmp"><img src="late.png">"#)]
        try MDictReaderTests.withDictionary(records, files: ["second.bmp": "disk"], archive: archive) { url, mdd in
            let root = url.deletingLastPathComponent()
            let access = try #require(MDictResourceAccess(mdxURL: url, selection: [root]))
            let dictionary = try MDictDictionary(mdxURL: url, mddURLs: mdd, resourceAccess: access)
            let initial = try #require(try dictionary.lookup("full"))
            #expect(initial.hasSuffix(#"<img src="second.bmp"><img src="late.png">"#))
            try Data("b".utf8).write(to: root.appendingPathComponent("late.png"))
            let next = try #require(try dictionary.lookup("light"))
            #expect(next.contains("data:image/png;base64,Yg=="))
            #expect(next.utf8.count > payload.utf8.count)
        }
    }

    @Test("Exhausted page allowance keeps the definition without poisoning the next lookup")
    func pageAllowance() throws {
        let html = #"<link rel="stylesheet" href="theme.css"><img src="image.png">definition"#
        let archive = ["theme.css": "p{}", "image.png": "a"]
        try MDictReaderTests.withDictionary([("word", html)], archive: archive) { url, mdd in
            let dictionary = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            for _ in 0 ..< 2 {
                #expect(try dictionary.lookup("word", resourceLimit: 0) == #"<img src="image.png">definition"#)
                #expect(try dictionary.lookup("word")?.contains("data:image/png;") == true)
            }
        }
    }

    @Test("Warm UTF-16 stylesheets obey the same source and output limits as a cold lookup")
    func stylesheetLimits() throws {
        let link = #"<link rel="stylesheet" href="theme.css">"#
        try MDictReaderTests.withDictionary([("word", link)]) { url, _ in
            let root = url.deletingLastPathComponent()
            let css = Data([0xFF, 0xFE]) + (try #require("body{}".data(using: .utf16LittleEndian)))
            for name in ["Fixture.css", "theme.css"] {
                try css.write(to: root.appendingPathComponent(name))
            }
            let access = try #require(MDictResourceAccess(mdxURL: url, selection: [root]))
            let dictionary = try MDictDictionary(mdxURL: url, resourceAccess: access)
            #expect(try dictionary.lookup("word", resourceLimit: 10) == "")
            #expect(try dictionary.lookup("word") == "<style>body{}</style><style>body{}</style>")
            #expect(try dictionary.lookup("word", resourceLimit: 10) == "")
        }
    }
}
