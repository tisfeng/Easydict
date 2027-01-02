//
//  TranslationResultLabel.swift
//  Easydict
//
//  Created by Ali Nawaz on 2026/10/26.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Explicit paragraph direction and alignment for results, independent of the interface language.
final class TranslationResultLabel: MarkdownLabel {
    // MARK: Internal

    var showsSentencePairs = false {
        didSet { if oldValue != showsSentencePairs { updateDisplayedText() } }
    }

    override func updateDisplayedText() {
        super.updateDisplayedText()
        guard let textStorage, textStorage.length > 0 else { return }

        // Work from a snapshot so paragraph edits preserve all inline rendering attributes.
        let rendered = NSAttributedString(attributedString: textStorage)
        let text = rendered.string as NSString
        var previousHasText = false
        let plainSpacing = markdownEnabled ? 0 : lineSpacing
        textStorage.beginEditing()
        var isSource = true
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: text.length),
            options: [.byParagraphs, .substringNotRequired]
        ) { _, contentRange, paragraphRange, _ in
            if self.showsSentencePairs, contentRange.length > 0 {
                if isSource {
                    textStorage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: contentRange)
                }
                isSource.toggle()
            }
            let original = rendered.attribute(.paragraphStyle, at: paragraphRange.location, effectiveRange: nil)
                as? NSParagraphStyle ?? .default
            let style = original.mutableCopy() as! NSMutableParagraphStyle
            // Preserve explicit blank lines and Markdown's own block spacing.
            if previousHasText, contentRange.length > 0, plainSpacing > 0 {
                style.paragraphSpacingBefore = plainSpacing
            }
            previousHasText = contentRange.length > 0
            guard style.alignment != .center else { return }
            let isCode = rendered.attribute(.markdownCodeBlock, at: paragraphRange.location, effectiveRange: nil)
                as? Bool ?? false
            // Natural alignment can follow the app locale. Resolve content explicitly so
            // a short final Urdu line aligns with the paragraph's right edge.
            let direction = isCode ? NSWritingDirection.leftToRight : Self.writingDirection(
                in: text,
                range: paragraphRange
            )
            if style.alignment == .natural {
                style.alignment = direction == .rightToLeft ? .right : .left
            }
            style.baseWritingDirection = direction
            textStorage.addAttribute(.paragraphStyle, value: style, range: paragraphRange)
        }
        textStorage.endEditing()
    }

    // MARK: Private

    // Unicode bidi classes skip neutral punctuation and numbers, including list markers.
    private static let firstStrongCharacter = try! NSRegularExpression(
        pattern: #"(?<rtl>[\p{bc=R}\p{bc=AL}])|\p{bc=L}"#
    )

    private static func writingDirection(in text: NSString, range: NSRange) -> NSWritingDirection {
        guard let match = firstStrongCharacter.firstMatch(in: text as String, range: range) else {
            return .leftToRight
        }
        return match.range(withName: "rtl").location != NSNotFound ? .rightToLeft : .leftToRight
    }
}
