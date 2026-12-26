//
//  MarkdownRendererTests.swift
//  EasydictTests
//
//  Created by Lin on 2026/4/30.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
@testable import Easydict
import Testing

// MARK: - MarkdownRendererTests

/// Behavior tests for ``MarkdownRenderer``.
@Suite("Markdown Renderer", .tags(.markdown, .unit))
struct MarkdownRendererTests {
    // MARK: Internal

    @Test("Plain text, whitespace preservation, empty input, and newline trimming")
    func plainAndWhitespaceHandling() {
        #expect(renderer.render("").length == 0)
        #expect(renderer.render("Hello").string == "Hello")
        #expect(renderer.render("Hello world.").string.trimmingCharacters(in: .newlines) == "Hello world.")
        #expect(renderer.render("2 * 3 * 4").string == "2 * 3 * 4")
        #expect(renderer.render("  indented line\n\tTabbed line").string == "  indented line\n\tTabbed line")
        #expect(renderer.render("path is foo_bar_baz today").string.contains("foo_bar_baz"))

        let multiBlock = renderer.render("## Title\n\nBody paragraph.\n\n")
        #expect(!multiBlock.string.hasSuffix("\n") && multiBlock.string.contains("Title") && multiBlock.string
            .contains("Body paragraph."))
    }

    @Test("Headings, inline emphasis, code, and links apply expected attributes")
    func inlineAndHeadingAttributes() throws {
        let heading = renderer.render("## Translation\nbody text")
        #expect(heading.string.contains("Translation") && heading.string.contains("body text"))
        let headingFont = try #require(heading.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(headingFont.pointSize > baseSize)

        let boldFont = try font(in: renderer.render("This is **bold** text."), for: "bold")
        #expect(boldFont.fontDescriptor.symbolicTraits.contains(.bold))

        let italicFont = try font(in: renderer.render("This is *italic* text."), for: "italic")
        #expect(italicFont.fontDescriptor.symbolicTraits.contains(.italic))

        let underscoreItalic = renderer.render("see _italic_ here")
        #expect(try font(in: underscoreItalic, for: "italic").fontDescriptor.symbolicTraits.contains(.italic))
        #expect(!underscoreItalic.string.contains("_italic_"))

        let boldItalic = renderer.render("This is ***super important*** here.")
        let biTraits = try font(in: boldItalic, for: "super important").fontDescriptor.symbolicTraits
        #expect(biTraits.contains(.bold) && biTraits.contains(.italic) && !boldItalic.string.contains("***"))

        let codeFont = try font(in: renderer.render("Run `swift build` now."), for: "swift build")
        #expect(codeFont.fontName.lowercased().contains("mono") || codeFont.fontDescriptor.symbolicTraits
            .contains(.monoSpace))

        let linked = renderer.render("Visit [Apple](https://apple.com).")
        let range = (linked.string as NSString).range(of: "Apple")
        #expect((linked.attribute(.link, at: range.location, effectiveRange: nil) as? URL)?
            .absoluteString == "https://apple.com")
    }

    @Test("Blocks, fences, blockquotes, lists, and streaming partial markers render safely")
    func blockAndStreamingFallback() {
        let fenced = renderer.render("Before\n```\nlet x = 1\n```\nAfter")
        #expect(fenced.string.contains("let x = 1") && !fenced.string.contains("```"))
        #expect(renderer.render("Intro\n```\npartial code line").string.contains("partial code line"))

        let quote = renderer.render("> a note\n> continued")
        #expect(quote.string.contains("a note") && !quote.string.contains("> a note"))

        let unordered = renderer.render("- first\n- second")
        #expect(unordered.string.contains("•") && unordered.string.contains("first") && unordered.string
            .contains("second"))

        let ordered = renderer.render("1. alpha\n2. beta")
        #expect(ordered.string.contains("1.") && ordered.string.contains("2.") && ordered.string.contains("alpha"))

        let partialBold = renderer.render("partial **bold without close")
        #expect(partialBold.string.contains("partial") && partialBold.string.contains("bold without close"))

        let mixed = renderer
            .render("## Translation\n在 TODOS.md 中标记里程碑 0。\n\n> **Marked** → 标记\n\n- First item\n- Second item").string
        #expect(mixed.contains("Translation") && mixed.contains("在 TODOS.md 中标记里程碑 0。"))
        #expect(mixed.contains("Marked") && mixed.contains("First item") && mixed.contains("Second item"))
        #expect(!mixed.contains("**") && !mixed.contains("##"))

        let perfSource = String(repeating: "## Heading\n**bold** and *italic* with `code`.\n", count: 16)
        let start = Date()
        for _ in 0 ..< 30 { _ = renderer.render(perfSource) }
        #expect(Date().timeIntervalSince(start) < 1.0)
    }

    @MainActor
    @Test("Leading terminal symbols do not replace the font of the entire label", arguments: [false, true])
    func terminalSymbolFont(markdown: Bool) throws {
        let label: ResultTextLabel = markdown ? MarkdownLabel(frame: .zero) : ResultTextLabel(frame: .zero)
        let font = NSFont.systemFont(ofSize: 18)
        label.font = font
        let source = "\u{E0B6} Hello 翻译内容\nSecond line 第二行"
        label.text = source
        let storage = try #require(label.textStorage)
        for _ in 0 ..< 3 {
            storage.fixAttributes(in: NSRange(location: 0, length: storage.length))
            label.updateDisplayedText()
        }
        #expect(label.font?.fontName == font.fontName && storage.string == source)
        for text in ["Hello", "翻译内容"] {
            let range = (storage.string as NSString).range(of: text)
            let textFont = try #require(storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
            #expect(textFont.fontName != "LastResort" && textFont.pointSize == 18)
        }
    }

    @Test("Nested lists keep continuation and child indentation")
    func nestedLists() throws {
        let result = renderer.render("- **Parent**\n  - Child\n    continued\n- Next")
        let parentStyle = try paragraphStyle(in: result, for: "Parent")
        let childStyle = try paragraphStyle(in: result, for: "Child")
        let continuedStyle = try paragraphStyle(in: result, for: "continued")
        let nextStyle = try paragraphStyle(in: result, for: "Next")
        #expect(childStyle.headIndent > parentStyle.headIndent)
        #expect(continuedStyle.headIndent == childStyle.headIndent)
        #expect(nextStyle.firstLineHeadIndent == parentStyle.firstLineHeadIndent)
        #expect(renderer.render("-\n  - Child").string == "•\t\n•\tChild")
    }

    @Test("Pipe tables use native cells and preserve column alignment")
    func tableLayout() throws {
        let result = renderer.render("| Word | Meaning |\n| :--- | ---: |\n| **envisage** | 设想 |\n\nAfter")
        #expect(try paragraphStyle(in: result, for: "envisage").textBlocks.first is NSTextTableBlock)
        #expect(try paragraphStyle(in: result, for: "设想").alignment == .right)
        #expect(try paragraphStyle(in: result, for: "After").textBlocks.isEmpty)
        #expect(!result.string.contains("**"))
    }

    @Test("Supported delimiters typeset fractions and retain TeX source", arguments: [
        #"$\frac{1}{2}$"#, #"\(\frac{1}{2}\)"#, #"$$\frac{1}{2}$$"#, #"\[\frac{1}{2}\]"#,
        #"$$\begin{align*}x &= 1 \\ y &= 2\end{align*}$$"#,
    ])
    func mathematicalDelimiters(source: String) throws {
        let result = renderer.render(source)
        let attachment = try #require(result.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
        #expect(attachment.bounds.height > baseSize)
        #expect(result.attribute(.markdownMathSource, at: 0, effectiveRange: nil) as? String == source)
    }

    @MainActor
    @Test("Formula source survives streaming, code spans, and selection copy")
    func mathSourcePreservation() throws {
        for source in [#"\(\frac{1}{"#, #"$\unknowncommand{x}$"#, #"Prices: $5 and $10"#, "$$\n- x^2\n\n> y"] {
            #expect(renderer.render(source).string == source)
        }
        #expect(renderer.render(#"`$x_1$` and ``\(x^2\)``"#).string == #"$x_1$ and \(x^2\)"#)
        #expect(renderer.render("```latex\n$x$\n```").string == "$x$")
        #expect(renderer.render("Cost **$5** and **$10**.").string == "Cost $5 and $10.")
        let linked = renderer.render("[price](https://example.com/$USD)")
        #expect(linked.string == "price")
        #expect((linked.attribute(.link, at: 0, effectiveRange: nil) as? URL)?
            .absoluteString == "https://example.com/$USD")

        let label = MarkdownLabel(frame: NSRect(x: 0, y: 0, width: 120, height: 200))
        let source = #"Formula: $\frac{1}{2}$"#
        label.text = source
        label.setSelectedRange(NSRange(location: 0, length: label.string.utf16.count))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        #expect(label.writeSelection(to: pasteboard, type: .string))
        #expect(pasteboard.string(forType: .string) == source)

        let container = NSTextContainer(containerSize: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        let layout = NSLayoutManager()
        let storage = NSTextStorage(attributedString: renderer.render(#"$$x_1+x_2+x_3+x_4+x_5+x_6+x_7+x_8$$"#))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        #expect(layout.usedRect(for: container).width <= 100)
    }

    // MARK: Private

    private let baseSize: CGFloat = 14

    private var renderer: MarkdownRenderer {
        MarkdownRenderer(
            baseFont: .systemFont(ofSize: baseSize),
            foregroundColor: .labelColor,
            lineSpacing: 4,
            paragraphSpacing: 0
        )
    }

    private func font(in result: NSAttributedString, for token: String) throws -> NSFont {
        let range = (result.string as NSString).range(of: token)
        try #require(range.location != NSNotFound)
        return try #require(result.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
    }

    private func paragraphStyle(in result: NSAttributedString, for token: String) throws -> NSParagraphStyle {
        let range = (result.string as NSString).range(of: token)
        try #require(range.location != NSNotFound)
        return try #require(result.attribute(
            .paragraphStyle,
            at: range.location,
            effectiveRange: nil
        ) as? NSParagraphStyle)
    }
}
