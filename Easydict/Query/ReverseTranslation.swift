//
//  ReverseTranslation.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Resolves a reverse query from a snapshot of the selectors and the first displayed translation.
/// A completed result carries its own direction even when another window has changed the defaults.
struct ReverseTranslation {
    // MARK: Lifecycle

    init?(model: QueryModel, result: QueryResult?, streaming: Bool) {
        let selectedFrom = model.userSourceLanguage
        let selectedTo = model.userTargetLanguage
        let automatic = selectedFrom == .auto && selectedTo == .auto
        guard selectedFrom != selectedTo || automatic else { return nil }

        let output = result?.textForQueryAction
        let ready = result?.queryText == model.queryText && result?.error == nil && result?.isLoading == false
            && (!streaming || result?.isStreamFinished == true) && output?.trim().isEmpty == false
        if automatic {
            guard ready else { return nil }
            self.source = .auto
            self.target = .auto
            self.input = output
        } else if ready, let result, result.from != result.to, result.from != .auto, result.to != .auto,
                  !result.from.rawValue.isEmpty, !result.to.rawValue.isEmpty {
            self.source = result.to
            self.target = result.from
            self.input = output
        } else {
            self.source = selectedTo
            self.target = selectedFrom
            self.input = nil
        }
    }

    // MARK: Internal

    let source: TranslationLanguage
    let target: TranslationLanguage
    let input: String?

    var keepsAutomaticSelection: Bool {
        source == .auto && target == .auto
    }
}
