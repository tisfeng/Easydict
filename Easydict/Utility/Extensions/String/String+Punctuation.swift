//
//  String+Punctuation.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/30.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - Punctuation

extension String {
    /// Point characters for list detection
    static let pointCharacters = ["•", "‧", "∙"]

    /// Dash characters for list detection
    static let dashCharacters = ["—", "-", "–"]

    /// End punctuation marks
    static let endPunctuationMarks = [
        ".", "。", "?", "？", "!", "！", ";", ":", "：", "..", "...", "…", "……",
    ]

    /// Check if text ends with a punctuation mark
    var hasEndPunctuationSuffix: Bool {
        guard let lastChar = last else { return false }
        return Self.endPunctuationMarks.contains(String(lastChar))
    }

    var isEndPunctuation: Bool {
        guard count == 1, let scalar = unicodeScalars.first else { return false }
        return CharacterSet.endPunctuationMarks.contains(scalar)
    }

    /// Check if a single character string is a punctuation mark
    var isPunctuationCharacter: Bool {
        guard count == 1, let scalar = unicodeScalars.first else { return false }
        return CharacterSet.punctuationCharacters.contains(scalar)
    }

    var hasPunctuationPrefix: Bool {
        guard let firstChar = first else { return false }
        return String(firstChar).isPunctuationCharacter
    }
}

// MARK: - CharacterSet

extension CharacterSet {
    /// Set of end punctuation marks
    static let endPunctuationMarks = CharacterSet(charactersIn: "。！？.!?;:…")
}
