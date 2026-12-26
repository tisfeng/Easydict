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
    func dictionaryExport() {
        let result = QueryResult()
        result.serviceTypeWithUniqueIdentifier = ServiceType.mDict.rawValue
        result.htmlString = """
        <!doctype html><html><head><script>helper()</script></head><body>\
        <details class="mdict-section" open><summary>Book</summary><div onclick="play()">\
        <html><head><title>Hidden</title><template><b>Hidden</b></template><body>\
        <b>word</b><img src="data:image/png;base64,YQ=="><style>p{color:red}</style>\
        <script>external()</script><a href="javascript:play()">sound</a></div></details></body></html>
        """
        let mappings = [
            AnkiFieldMapping(ankiField: "Back", variable: .fullResult),
            AnkiFieldMapping(ankiField: "HTML", variable: .dictionaryHTML),
        ]
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: mappings)
        let preview = AnkiTemplateRenderer.preview(from: result, mappings: mappings)
        let expected = "<div><strong>Book</strong><br><div><b>word</b>sound</div></div>"
        #expect(fields == ["Back": expected, "HTML": expected])
        #expect(preview.fields.map(\.value) == [expected, expected])
    }
}
