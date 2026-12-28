//
//  MDictEntryRendererTests.swift
//  EasydictTests
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("MDict entry rendering", .tags(.unit))
struct MDictEntryRendererTests {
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
            try MDictReaderTests.withDictionary(records, attributes: flag + " StyleSheet=\"\(styles)\"") { mdx, _ in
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
        try MDictReaderTests.withDictionary([("word", "`1`bold`2`plain`3`end")], attributes: attributes) { mdx, _ in
            let actual = try MDictDictionary(mdxURL: mdx).lookup("word")
            #expect(actual == "<b>bold</b>plain&#10;end&lt;")
        }
    }

    @Test("Inline and companion scripts resolve media assignments without rewriting rejected script sources")
    func scriptMediaAssignments() throws {
        let html = #"<script>var image = new Image(); image.src = 'icon.png';</script><script src="run.js"></script>"#
            + #"<script src="disk.png"></script>"#
        let files = ["run.js": "video.poster='disk.png';", "disk.png": "b"]
        try MDictReaderTests.withDictionary([("word", html)], files: files, archive: ["icon.png": "a"]) { mdx, mdd in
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

    @Test("Only active links suppress base CSS and media bindings work across markup and scripts")
    func inlineMediaBindings() throws {
        let comment = #"<!-- <link rel="stylesheet" href="Fixture.css"> -->"#
        let html = comment + #"<img alt="a > b" src="icon.png" srcset="icon.png 1x">"#
            + #"<button data-src="clip.mp3" onclick="document.getElementById('pic').src='icon.png'">Play</button>"#
            + "<script>var src='icon.png'; image.src=src;</script>"
        let archive = ["icon.png": "a", "clip.mp3": "b"]
        try MDictReaderTests
            .withDictionary([("word", html)], files: ["Fixture.css": ".base{}"], archive: archive) { mdx, mdd in
                let dictionary = try MDictDictionary(mdxURL: mdx, mddURLs: mdd)
                for _ in 0 ..< 2 {
                    let result = try #require(try dictionary.lookup("word"))
                    #expect(result.hasPrefix("<style>.base{}</style>" + comment))
                    #expect(result
                        .contains(#"src="data:image/png;base64,YQ==" srcset="data:image/png;base64,YQ== 1x""#))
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
        try MDictReaderTests.withDictionary([("word", html)], archive: ["a.png": "a", "c.png": "c"]) { mdx, mdd in
            let actual = try MDictDictionary(mdxURL: mdx, mddURLs: mdd).lookup("word")
            #expect(actual == expected)
        }
    }

    @Test("Inert markup stays untouched and exact attributes control resource loading")
    func markupContexts() throws {
        let inert = #"<template><template><link rel="stylesheet" href="Fixture.css"></template></template>"#
            + #"<script data-src="lazy.js"></script><link rel="stylesheet" data-href="theme.css">"#
            + #"<textarea><img src="pic.png"></textarea>"#
        let active = #"<a href="javascript:void(pic.src='pic.png')">show</a><script>var poster='pic.png';video.poster=poster;</script>"#
        let archive = ["pic.png": "a", "lazy.js": "lazy()", "theme.css": ".bad{}"]
        try MDictReaderTests.withDictionary(
            [("word", inert + active)],
            files: ["Fixture.css": ".base{}"],
            archive: archive
        ) { url, mdd in
            let dictionary = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let expected = "<style>.base{}</style>" + inert + active.replacingOccurrences(
                of: "pic.png",
                with: "data:image/png;base64,YQ=="
            )
            for _ in 0 ..< 2 {
                #expect(try dictionary.lookup("word") == expected)
            }
        }
    }

    @Test("Script text and raw markup keep unrelated URLs while style attributes resolve")
    func scopedURLs() throws {
        let text = #"url(icon.png) entry://literal <script>var message = "url(icon.png)"</script>"#
        let link = #"<a href="ENTRY://next" style="background:url(icon.png)">word</a>"#
        try MDictReaderTests.withDictionary([("word", text + link)], archive: ["icon.png": "a"]) { url, mdd in
            let rendered = try #require(try MDictDictionary(mdxURL: url, mddURLs: mdd).lookup("word"))
            #expect(rendered.hasPrefix(text))
            #expect(rendered.contains("mdict-entry://next"))
            #expect(rendered.contains("url(data:image/png;base64,YQ==)"))
        }
    }

    @Test("Linked styles use whole relation tokens and retain their CSS directory")
    func stylesheetRelations() throws {
        let inert = #"<link rel="not-stylesheet" href="css/page.css">"#
            + #"<link rel="alternate stylesheet" title="Dark" href="css/page.css">"#
        let html = inert + "<link rel='StyleSheet ' href='css/page.css'>" +
            "<link rel='preload\tSTYLESHEET' href='css/page.css' media=print>"
        let archive = ["css/page.css": "b{background:url(a.png)}", "css/a.png": "a"]
        try MDictReaderTests.withDictionary([("word", html)], archive: archive) { url, mdd in
            let dict = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let css = "b{background:url(data:image/png;base64,YQ==)}"
            #expect(try dict.lookup("word") == inert + "<style>\(css)</style><style media=\"print\">\(css)</style>")
        }
    }

    @Test("Style bindings share the media budget with assignments and leave examples alone")
    func scriptStyles() throws {
        let example = #"<script>/* img.src='b.png' */ var text="img.src='b.png'";"#
        let html = example + "img.style.backgroundImage='url(a.png)';img.src='b.png';</script>"
            + #"<button onclick="this.style.cssText='background:url(a.png)'">Show</button>"#
        try MDictReaderTests.withDictionary([("word", html)], archive: ["a.png": "a", "b.png": "b"]) { url, mdd in
            let dict = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let image = "data:image/png;base64,YQ=="
            let expected = example + "img.style.backgroundImage='url(\(image))';img.src='b.png';</script>"
            for _ in 0 ..< 2 {
                #expect(try dict.lookup("word", resourceLimit: image.utf8.count)?.hasPrefix(expected) == true)
                let result = try #require(try dict.lookup("word"))
                #expect(result.hasPrefix(example))
                #expect(result.contains("background:url(\(image))"))
                #expect(result.contains("img.src='data:image/png;base64,Yg=='"))
            }
        }
    }

    @Test("Regular expressions, division and comments preserve subsequent literal bindings")
    func scriptTokenBoundaries() throws {
        let prefix = #"""
        <script>var slash=/\//g; if (ok()) /\//.test(path); var pattern=/["'/]src='ignore.png'/;
        var ratio=width() / height / 2; // img.src='ignore.png'
        function check(){return /[//]/.test('/')} /* audio.src='ignore.png' */
        """#
        let active = #"var slash=/\//g; image.src /* icon */ = 'icon.png';"#
            + #"if (ok()) {} /\//.test(path); new Audio('clip.mp3');</script>"#
        let archive = ["icon.png": "a", "clip.mp3": "b", "ignore.png": "c"]
        try MDictReaderTests.withDictionary([("word", prefix + active)], archive: archive) { url, mdd in
            let dict = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let expected = active.replacingOccurrences(of: "icon.png", with: "data:image/png;base64,YQ==")
                .replacingOccurrences(of: "clip.mp3", with: "data:audio/mpeg;base64,Yg==")
            #expect(try dict.lookup("word") == prefix + expected)
        }
    }

    @Test("Only HTML bindings resolve generated media and share the entry budget in source order")
    func generatedMarkup() throws {
        let inert = #"<script>const example = '<img src="icon.png">';"#
            + #"document.write('<template><img src="icon.png"></template>');"#
        let write = #"document.write(format('<img src="example.png">'), '<img alt="a > b" src="icon.png">');"#
        let rest = #"box.innerHTML='<br>'+"<img src=\"icon.png\">";</script><img src="icon.png">"#
        let uri = "data:image/png;base64,YQ=="
        let archive = ["icon.png": "a", "example.png": "b"]
        try MDictReaderTests.withDictionary([("word", inert + write + rest)], archive: archive) { url, mdd in
            let dict = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let first = inert + write.replacingOccurrences(of: "icon.png", with: uri)
            for _ in 0 ..< 2 {
                #expect(try dict.lookup("word", resourceLimit: uri.utf8.count) == first + rest)
                #expect(try dict.lookup("word") == first + rest.replacingOccurrences(of: "icon.png", with: uri))
            }
        }
    }

    @Test("HTML inside an event handler retains both layers of quoting and file permissions")
    func generatedEventMarkup() throws {
        let html = #"<button onclick="box.innerHTML='&lt;img src=&quot;local.png&quot;&gt;'">Show</button>"#
        try MDictReaderTests.withDictionary([("word", html)], files: ["local.png": "a"]) { url, mdd in
            #expect(try MDictDictionary(mdxURL: url).lookup("word") == html)
            let access = try #require(MDictResourceAccess(mdxURL: url, selection: [url.deletingLastPathComponent()]))
            let dict = try MDictDictionary(mdxURL: url, mddURLs: mdd, resourceAccess: access)
            let expected = #"<button onclick="box.innerHTML='<img src=&quot;data:image/png;base64,YQ==&quot;>'">Show</button>"#
            #expect(try dict.lookup("word") == expected)
        }
    }

    @Test(
        "Mixed script references consume the media allowance in source order",
        arguments: ["", "sound://", "mdict-sound://"]
    )
    func scriptBudgetOrder(scheme: String) throws {
        let path = scheme + "a (UK).mp3"
        let html = "<script>new Audio('\(path)'); player.src='b.mp3';</script>"
        try MDictReaderTests.withDictionary([("word", html)], archive: ["a (UK).mp3": "a", "b.mp3": "b"]) { url, mdd in
            let dictionary = try MDictDictionary(mdxURL: url, mddURLs: mdd)
            let expected = html.replacingOccurrences(of: path, with: "data:audio/mpeg;base64,YQ==")
            #expect(try dictionary.lookup("word", resourceLimit: 32) == expected)
        }
    }
}
