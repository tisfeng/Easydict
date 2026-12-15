//
//  BackgroundQuery.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Background language detection and copy-only OCR have no table, controls or window services.
@MainActor
final class BackgroundQuery: NSObject {
    // MARK: Internal

    @objc
    func detect(_ text: String, completion: ((String) -> ())?) {
        let model = languageDetector.queryModel
        model.inputText = text
        let query = model.queryText
        languageDetector.detectText(query) { current, _ in
            guard current.queryText == query else { return }
            completion?(current.detectedLanguage.rawValue)
        }
    }

    @objc
    func recognize(_ image: NSImage, screen: NSScreen?, point: CGPoint) {
        screenshotDetector?.cancelOCR()
        let model = QueryModel()
        model.userSourceLanguage = MyConfiguration.shared.fromLanguage
        model.userTargetLanguage = MyConfiguration.shared.toLanguage
        model.actionType = .screenshotOCR
        model.ocrImage = image
        let detector = DetectManager(model: model)
        screenshotDetector = detector
        detector.ocrAndDetectText { [weak self, weak detector] current, error in
            guard let self, let detector, detector === screenshotDetector else { return }
            screenshotDetector = nil
            if (error as? CocoaError)?.code == .userCancelled { return }
            AnalyticsService.logEvent(withName: "ocr", parameters: [
                "detectedLanguage": current.detectedLanguage.rawValue, "actionType": current.actionType.rawValue,
            ])
            if let error {
                EZToastBridge.showOCRError(error as NSError, screen: screen)
            } else {
                current.inputText.copyToPasteboard()
                EZToastBridge.showCopied(near: point, hasPoint: screen != nil, screen: screen)
            }
        }
    }

    // MARK: Private

    private let languageDetector = DetectManager()
    private var screenshotDetector: DetectManager?
}
