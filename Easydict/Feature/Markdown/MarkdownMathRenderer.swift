//
//  MarkdownMathRenderer.swift
//  Easydict
//
//  Created by MoonMao on 2026/10/23.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SwiftMath

// MARK: - MarkdownMathRenderer

/// Typesets completed formulas once and keeps a bounded cache across streaming updates.
@MainActor
enum MarkdownMathRenderer {
    // MARK: Internal

    static func render(
        latex: String,
        source: String,
        font: NSFont,
        color: NSColor,
        display: Bool
    )
        -> NSAttributedString? {
        guard !latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let rgb = color.usingColorSpace(.deviceRGB) else { return nil }
        let key =
            "\(display)|\(font.pointSize)|\(rgb.redComponent),\(rgb.greenComponent),\(rgb.blueComponent),\(rgb.alphaComponent)|\(latex)" as NSString
        let formula: Formula
        if let cached = cache.object(forKey: key) {
            formula = cached
        } else {
            let normalized = normalizedLatex(latex, display: display)
            guard let rendered = typeset(normalized, size: font.pointSize, color: rgb, display: display)
            else { return nil }
            formula = rendered
            cache.setObject(formula, forKey: key)
        }
        let attachment = MarkdownMathAttachment()
        attachment.image = formula.image
        attachment.bounds = NSRect(
            x: 0,
            y: -formula.descent,
            width: formula.image.size.width,
            height: formula.image.size.height
        )
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(.markdownMathSource, value: source, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: Private

    private final class Formula {
        // MARK: Lifecycle

        init(image: NSImage, descent: CGFloat) { self.image = image; self.descent = descent }

        // MARK: Internal

        let image: NSImage
        let descent: CGFloat
    }

    private static let cache: NSCache<NSString, Formula> = {
        let cache = NSCache<NSString, Formula>()
        cache.countLimit = 256
        return cache
    }()

    private static let namedText = try! NSRegularExpression(
        pattern: #"(?<!\\)((?:\\\\)*)\\(text|operatorname(\*)?)\{((?:\\[, ]|[^{}\\])+)\}"#
    )

    private static func typeset(_ latex: String, size: CGFloat, color: NSColor, display: Bool) -> Formula? {
        // Nested math cannot be represented by a literal text atom. Check before matching
        // simple groups, since braced scripts also bypass that matcher and lose non-Latin text.
        if latex.contains("$"), latex.contains(#"\text{"#), latex.contains(where: { !$0.isASCII }),
           latex.range(of: #"(?<!\\)(?:\\\\)*\$"#, options: .regularExpression) != nil {
            return nil
        }
        let labelMode: MTMathUILabelMode = display ? .display : .text
        var textAtoms: [String: MTMathAtom] = [:]
        let teX = NSMutableString(string: latex)
        let source = latex as NSString
        var markerPrefix = "edmathtext"
        while latex.contains(markerPrefix) { markerPrefix += "x" }
        for match in namedText.matches(in: latex, range: NSRange(location: 0, length: source.length)).reversed() {
            let content = source.substring(with: match.range(at: 4))
            let command = source.substring(with: match.range(at: 2))
            let atom: MTMathAtom
            if command == "text" {
                guard content.contains(where: { !$0.isASCII }),
                      let roman = MTMathListBuilder.build(fromString: #"\text{a}"#)?.atoms.first else { continue }
                roman.type = .ordinary
                roman.nucleus = content.replacingOccurrences(of: #"\,"#, with: "\u{2009}")
                    .replacingOccurrences(of: #"\ "#, with: " ")
                    .replacingOccurrences(of: "~", with: "\u{00A0}")
                atom = roman
            } else {
                // A literal operator atom cannot represent scripts inside its name.
                guard !content.contains(where: { "_^'".contains($0) }) else { return nil }
                let name = content.replacingOccurrences(of: #"\,"#, with: "\u{2009}")
                    .replacingOccurrences(of: #"\ "#, with: " ")
                atom = MTMathAtomFactory.operatorWithName(name, limits: command.hasSuffix("*"))
            }
            // Parse with a temporary inner atom so scripts stay attached to the whole operator.
            let marker = markerPrefix + String(textAtoms.count)
            textAtoms[marker] = atom
            let precedingSlashes = source.substring(with: match.range(at: 1))
            teX.replaceCharacters(in: match.range, with: precedingSlashes + "\\left.\\color{\(marker)}{a}\\right.")
        }

        if textAtoms.isEmpty {
            var renderer = MathImage(latex: latex, fontSize: size, textColor: color, labelMode: labelMode)
            let (error, image, layout) = renderer.asImage()
            guard error == nil, let image, let layout,
                  validSize(image.size) else { return nil }
            return Formula(image: image, descent: layout.descent)
        }

        var error: NSError?
        guard let list = MTMathListBuilder.build(fromString: teX as String, error: &error),
              error == nil else { return nil }
        let label = MTMathUILabel(frame: .zero)
        label.fontSize = size
        label.textColor = color
        label.labelMode = labelMode
        label.mathList = list
        // The label serializes the list on assignment, before custom operators replace the placeholders.
        restoreTextAtoms(in: list, replacements: &textAtoms)
        guard textAtoms.isEmpty else { return nil }
        let dimensions = label.fittingSize
        let imageSize = NSSize(width: ceil(dimensions.width), height: ceil(dimensions.height))
        guard validSize(imageSize) else { return nil }
        label.frame.size = imageSize
        label.layout()
        guard let displayList = label.displayList else { return nil }
        let image = NSImage(size: imageSize, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            displayList.draw(context)
            context.restoreGState()
            return true
        }
        return Formula(image: image, descent: displayList.descent)
    }

    private static func validSize(_ size: NSSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    private static func restoreTextAtoms(in list: MTMathList, replacements: inout [String: MTMathAtom]) {
        for (index, original) in list.atoms.enumerated() {
            var children = [original.subScript, original.superScript].compactMap { $0 }
            switch original {
            case let inner as MTInner:
                if let marker = inner.innerList?.atoms.first as? MTMathColor,
                   let text = replacements.removeValue(forKey: marker.colorString) {
                    text.subScript = original.subScript
                    text.superScript = original.superScript
                    list.atoms[index] = text
                } else if let contents = inner.innerList {
                    children.append(contents)
                }
            case let fraction as MTFraction:
                children += [fraction.numerator, fraction.denominator].compactMap { $0 }
            case let radical as MTRadical:
                children += [radical.radicand, radical.degree].compactMap { $0 }
            case let table as MTMathTable:
                children += table.cells.flatMap { $0 }
            case let accent as MTAccent:
                if let contents = accent.innerList { children.append(contents) }
            case let overline as MTOverLine:
                if let contents = overline.innerList { children.append(contents) }
            case let underline as MTUnderLine:
                if let contents = underline.innerList { children.append(contents) }
            case let color as MTMathColor:
                if let contents = color.innerList { children.append(contents) }
            case let color as MTMathTextColor:
                if let contents = color.innerList { children.append(contents) }
            case let color as MTMathColorbox:
                if let contents = color.innerList { children.append(contents) }
            default:
                break
            }
            for child in children { restoreTextAtoms(in: child, replacements: &replacements) }
        }
    }

    /// SwiftMath's aligned/gather environments provide the unnumbered layout used in result cards.
    private static func normalizedLatex(_ latex: String, display: Bool) -> String {
        // SwiftMath supports bold Greek letters through \bm and uses \frac for both fraction styles.
        var result = latex
        // Preserve actual row breaks in alignment environments.
        if !result.contains(#"\begin{"#) {
            result = result.replacingOccurrences(
                // Markdown can escape both the closing norm bar and its subscript.
                of: #"(?<!\\)(\\\\\|)\\_(?=\\)"#, with: "$1_", options: .regularExpression
            ).replacingOccurrences(
                of: #"(?<!\\)\\\\(?=[{}|;,])"#,
                with: "\\\\",
                options: .regularExpression
            )
        }
        // A braced suffix alone does not make a literal underscore a subscript.
        // Repair simple variable indices and operator limits without changing identifiers.
        result = result.replacingOccurrences(
            of: #"(?<![A-Za-z0-9\\])([A-Za-z])\\_(?=\{(?:[0-9]+|[A-Za-z])\})"#,
            with: "$1_", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)(\\(?:sup|inf|lim|sum|prod|operatorname\\\*\{[^{}]*\}))\\_(?=\{)"#,
            with: "$1_", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)((?:\\\\)*)\\operatorname\\\*"#, with: #"$1\\operatorname*"#, options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)((?:\\\\)*)\\middle\s*\|"#, with: #"$1\\mid "#, options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)((?:\\\\)*)\\(?:big|Big)(?:g)?[lrm]?\s*(?:\.|(?=[(\[)\]\\|]))"#,
            with: "$1",
            options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)((?:\\\\)*)\\boldsymbol(?![A-Za-z])"#,
            with: #"$1\\bm"#,
            options: .regularExpression
        ).replacingOccurrences(
            of: #"(?<!\\)((?:\\\\)*)\\[dt]frac(?![A-Za-z])"#,
            with: #"$1\\frac"#,
            options: .regularExpression
        )
        if display {
            // Keep a simple equation number visible when SwiftMath cannot parse \tag.
            result = result.replacingOccurrences(
                of: #"(?<!\\)((?:\\\\)*)\\tag\{([A-Za-z0-9.\-]+)\}"#,
                with: #"$1\\qquad ($2)"#,
                options: .regularExpression
            )
        }
        for (environment, replacement) in [
            ("align", "aligned"), ("align*", "aligned"), ("gather*", "gather"),
            ("equation", ""), ("equation*", ""),
        ] {
            for boundary in ["begin", "end"] {
                result = result.replacingOccurrences(
                    of: "\\\(boundary){\(environment)}",
                    with: replacement.isEmpty ? "" : "\\\(boundary){\(replacement)}"
                )
            }
        }
        return result
    }
}

// MARK: - MarkdownMathAttachment

/// Fits wide equations into the text container without changing the original image.
private final class MarkdownMathAttachment: NSTextAttachment {
    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint,
        characterIndex charIndex: Int
    )
        -> NSRect {
        let width = max(1, lineFrag.width - (textContainer?.lineFragmentPadding ?? 0) * 2)
        let scale = min(1, width / max(1, bounds.width))
        return NSRect(x: 0, y: bounds.minY * scale, width: bounds.width * scale, height: bounds.height * scale)
    }
}

extension NSAttributedString.Key {
    static let markdownMathSource = NSAttributedString.Key("EDMarkdownMathSource")
}
