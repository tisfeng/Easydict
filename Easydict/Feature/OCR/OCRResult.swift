//
//  OCRResult.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/30.
//  Copyright © 2022 izual. All rights reserved.
//

import Foundation

// MARK: - OCRText

/// A line of recognized text.
public final class OCRText {
    var text = ""
}

// MARK: - OCRResult

public final class OCRResult {
    var from: TranslationLanguage = .auto
    var to: TranslationLanguage = .auto
    var ocrTextArray: [OCRText] = []
    var texts: [String] = []
    var mergedText = ""
    var raw: Any?
    var confidence: CGFloat = 0
}
