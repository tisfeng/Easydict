//
//  BackgroundQuery.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Background language detection and copy-only OCR have no table, controls or window services.
@MainActor
final class BackgroundQuery {
    // MARK: Internal

    func detect(_ text: String, completion: ((String) -> ())?) {
        let model = languageDetector.queryModel
        model.inputText = text
        let query = model.queryText
        languageDetector.detectText(query) { current, _ in
            guard current.queryText == query else { return }
            completion?(current.detectedLanguage.rawValue)
        }
    }

    func recognize(_ image: NSImage, screen: NSScreen?, point: CGPoint) {
        recognition?.cancelOCR()
        // Keep automatic detection independent of window language changes during recognition.
        let model = QueryModel(observeLanguageDefaults: false)
        model.userTargetLanguage = AppConfiguration.shared.toLanguage
        model.actionType = .screenshotOCR
        model.ocrImage = image
        let detector = OCRController(model: model)
        recognition = detector
        detector.ocrAndDetectText { [weak self, weak detector] current, error in
            guard let self, let detector, detector === recognition else { return }
            recognition = nil
            if (error as? CocoaError)?.code == .userCancelled { return }
            AnalyticsService.logEvent(withName: "ocr", parameters: [
                "detectedLanguage": current.detectedLanguage.rawValue, "actionType": current.actionType.rawValue,
            ])
            if let error {
                AppToast.showOCRError(error, on: screen)
            } else {
                current.inputText.copyToPasteboard()
                AppToast.showCopied(near: screen == nil ? nil : point, on: screen)
            }
        }
    }

    // MARK: Private

    private let languageDetector = LanguageDetector()
    private var recognition: OCRController?
}
