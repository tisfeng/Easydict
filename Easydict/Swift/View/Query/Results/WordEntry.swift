//
//  WordEntry.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// An ordered snapshot of a dictionary entry. A streaming translation may change independently.
struct WordEntry: Equatable {
    // MARK: Lifecycle

    init(_ word: EZTranslateWordResult) {
        var lines = (word.phonetics ?? []).map(Line.pronunciation)
        if let tags = word.tags?.filter({ !$0.isEmpty }), !tags.isEmpty {
            lines.append(.tags(tags))
        }
        for part in word.parts ?? [] {
            lines.append(.meaning(part: part.part ?? "", text: part.means.joined(separator: "; ")))
        }
        for form in word.exchanges ?? [] {
            lines.append(.inflections(name: form.name, words: form.words))
        }
        for (title, parts) in [
            (NSLocalizedString("synonyms", comment: ""), word.synonyms),
            (NSLocalizedString("antonyms", comment: ""), word.antonyms),
            (NSLocalizedString("collocation", comment: ""), word.collocation),
        ] {
            guard let parts, !parts.isEmpty else { continue }
            lines.append(.heading(title))
            for part in parts where !part.means.isEmpty {
                lines.append(.related(part: part.part ?? "", words: Array(part.means.prefix(5))))
            }
        }
        var previous: String?
        for phrase in (word.simpleWords ?? []).prefix(3) {
            let part = phrase.part.flatMap { $0.isEmpty || $0 == previous || phrase.showPartMeans ? nil : $0 }
            if let part { previous = part }
            lines.append(.phrase(part: part, word: phrase.word, meaning: phrase.meansText))
        }
        if let etymology = word.etymology, !etymology.isEmpty {
            lines.append(.etymology(etymology))
        }
        self.lines = lines
    }

    // MARK: Internal

    enum Line: Equatable {
        case pronunciation(EZWordPhonetic)
        case tags([String])
        case meaning(part: String, text: String)
        case inflections(name: String, words: [String])
        case heading(String)
        case related(part: String, words: [String])
        case phrase(part: String?, word: String, meaning: String)
        case etymology(String)
    }

    let lines: [Line]
}
