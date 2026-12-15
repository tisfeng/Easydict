//
//  OCRResult.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/30.
//  Copyright © 2022 izual. All rights reserved.
//

import Foundation

// MARK: - OCRText

/// Per-line source and translation as returned by bilingual OCR providers.
public final class OCRText: NSObject {
    var text = ""
    var translatedText: String?
}

// MARK: - OCRResult

public final class OCRResult: NSObject {
    var from: Language = .auto
    var to: Language = .auto
    var ocrTextArray: [OCRText] = []
    var texts: [String] = []
    var mergedText = ""
    var raw: Any?
    var confidence: CGFloat = 0
}
