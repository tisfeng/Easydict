//
//  AnkiTemplateRendererTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("Anki template rendering")
struct AnkiTemplateRendererTests {
    @Test("Templates escape text, keep unknown tokens and preserve dictionary HTML")
    func mixedTemplate() {
        let result = QueryResult()
        result.queryText = "A & B"
        result.translatedResults = ["<one>", "two"]
        result.htmlString = "<b>entry</b>"
        var mapping = AnkiFieldMapping(ankiField: " Back ", variable: .fullResult)
        mapping.template = "{word}: {Translation} / {Unknown} / {DictionaryHTML}"
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: [mapping])
        #expect(fields["Back"] == "A &amp; B: &lt;one&gt;<br>two / {Unknown} / <b>entry</b>")
    }

    @Test("Preview keeps plain variables literal and renders the same HTML as submission")
    func customPreview() {
        let result = QueryResult()
        result.queryText = "A & B <br>"
        result.translatedResults = ["first", "second"]
        var mapping = AnkiFieldMapping(ankiField: "Back", variable: .word)
        mapping.template = "<b>{Word}</b><hr>{Translation}"
        let preview = AnkiTemplateRenderer.preview(from: result, mappings: [mapping])
        let word = preview.values.first { $0.field == .word }
        #expect(word?.value == result.queryText)
        #expect(word?.isHTML == false)
        #expect(preview.values.first { $0.field == .fullResult }?.isHTML == false)
        #expect(preview.fields.first?.value == "<b>A &amp; B &lt;br&gt;</b><hr>first<br>second")
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: [mapping])
        #expect(preview.fields.first?.value == fields["Back"])
    }

    @Test("Apple Dictionary previews preserve embedded entries for HTML rendering")
    func embeddedDictionaryPreview() throws {
        let entry = #"<?xml version="1.0"?><b>noun</b><br>A &amp; B<script>hidden()</script>"#
        let page = try #require(DictionaryHTMLRenderer.render(
            word: "book",
            sections: [DictionaryHTMLSection(title: "Terms", html: entry)],
            baseHTML: "<html><body></body></html>"
        ))
        let result = QueryResult()
        result.serviceTypeWithUniqueIdentifier = ServiceType.appleDictionary.rawValue
        result.htmlString = page.htmlString
        let mapping = AnkiFieldMapping(ankiField: "Back", variable: .fullResult)
        let preview = AnkiTemplateRenderer.preview(from: result, mappings: [mapping])
        #expect(preview.fields.first?.value == page.htmlString)
        #expect(preview.values.first { $0.field == .fullResult }?.isHTML == true)
        #expect(preview.values.first { $0.field == .dictionaryHTML }?.value == page.htmlString)
    }

    @Test("Dictionary preview preserves mapping order and submits identical rich text")
    func dictionaryPreview() {
        let result = QueryResult()
        result.queryText = "term"
        result.serviceTypeWithUniqueIdentifier = ServiceType.mDict.rawValue
        result.htmlString = "<div>term &amp; meaning</div>"
        result.htmlStrings = ["other entry"]
        let mappings = AnkiFieldMapping.defaultMappings(ankiFields: ["Word", "Meaning"])
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: mappings)
        let preview = AnkiTemplateRenderer.preview(from: result, mappings: mappings).fields
        #expect(fields["Meaning"] == result.htmlString)
        #expect(preview.map(\.id) == mappings.map(\.id))
        #expect(preview.map(\.value) == ["term", "<div>term &amp; meaning</div>"])
        for field in preview {
            #expect(fields[field.ankiField] == field.value)
        }
    }

    @Test("MDict previews and submitted fields contain formatted text without page resources")
    func dictionaryExport() throws {
        let result = QueryResult()
        result.serviceTypeWithUniqueIdentifier = ServiceType.mDict.rawValue
        result.htmlString = """
        <!doctype html><html><head><script>helper()</script></head><body>\
        <details class="mdict-section" open><summary>Book</summary><div onclick="play()">\
        <html><head><title>Hidden</title><template><b>Hidden</b></template><body>\
        <style>.definition { display: none; color: navy }</style>
        <div class="definition" onclick="show()">meaning</div>
        <span style="display:NoNe ! IMPORTANT; font-style:italic">example</span>
        <script>function show() {}</script>
        <b>word</b><img src="data:image/png;base64,YQ=="><style>p{display:block;color:red}</style>\
        <script>external()</script><a href="javascript:play()">sound</a></div></details></body></html>
        """
        let mappings = [
            AnkiFieldMapping(ankiField: "Back", variable: .fullResult),
            AnkiFieldMapping(ankiField: "HTML", variable: .dictionaryHTML),
        ]
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: mappings)
        let preview = AnkiTemplateRenderer.preview(from: result, mappings: mappings)
        let expected = try #require(fields["Back"])
        #expect(expected.contains("<summary>Book</summary>"))
        #expect(expected.contains(".definition{color:navy}"))
        #expect(expected.contains(#"<div class="definition">meaning</div>"#))
        #expect(expected.contains(#"<span style="font-style:italic">example</span>"#))
        #expect(!expected.contains("show()"))
        #expect(expected.contains("<b>word</b>sound"))
        #expect(expected.contains(".mdict-entry p{display:block;color:red}"))
        for forbidden in ["Hidden", "external()", "javascript:", "play()", "data:image", "helper()"] {
            #expect(!expected.contains(forbidden))
        }
        #expect(fields["HTML"] == expected)
        #expect(preview.fields.map(\.value) == [expected, expected])
        #expect(preview.values.first { $0.field == .dictionaryHTML }?.value == expected)
    }

    @Test("MDict styles stay inside their book and cannot import resources or style the card")
    func scopedStyles() {
        let html = """
        <details class="mdict-section"><div class="mdict-entry">
        <style>
          /* example */ .pos, #level {color:Navy; background:url(https://invalid)}
          body > .pos {font-style:italic}
          body>#level {font-weight:bold}
          body > .pos + .card {font-size:999px}
          .pos::before { content:'n.' }
          @media all { body { color:leak } }
          @import "remote";
          .x { background:u\\72l(remote); color:var(--remote) }
          .x + .card { font-size:999px }
        </style>
        <span id="level" class="pos" style="font-weight:bold;position:fixed">noun</span>
        </div></details>
        <details class="mdict-section"><div class="mdict-entry">
        <style media="print">.pos{display:none}</style>
        <style media="screen">
          @font-face{src:url(data:font/woff;base64,\(String(repeating: "A", count: 270_000)))}
          .pos{color:green}
        </style><span class="pos">verb</span>
        </div></details>
        """
        let output = MDictAnkiExporter.fragment(html)
        #expect(output
            .contains(".ez-md-1 .mdict-entry .pos,.ez-md-card .ez-md-1 .mdict-entry #ez-md-1-level{color:Navy}"))
        #expect(output.contains(".ez-md-1 .mdict-entry > .pos{font-style:italic}"))
        #expect(output.contains(".ez-md-1 .mdict-entry > #ez-md-1-level{font-weight:bold}"))
        #expect(output.contains(".ez-md-2 .mdict-entry .pos{color:green}"))
        #expect(output.contains(".pos::before{content:'n.'}"))
        #expect(output.contains("id=\"ez-md-1-level\""))
        #expect(output.contains("style=\"font-weight:bold\""))
        for forbidden in ["invalid", "remote", "leak", "999px", "fixed", "display:none", "base64"] {
            #expect(!output.contains(forbidden))
        }
    }
}
