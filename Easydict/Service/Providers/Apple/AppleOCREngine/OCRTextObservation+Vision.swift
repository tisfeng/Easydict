//
//  OCRTextObservation+Vision.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Vision

@available(macOS 15.0, *)
extension [RecognizedTextObservation] {
    func toOCRTextObservations() -> [OCRTextObservation] {
        compactMap { observation in
            let candidates = observation.topCandidates(3).map {
                OCRRecognizedText(string: $0.string, confidence: $0.confidence)
            }
            return OCRTextObservation(
                box: observation.boundingBox.cgRect,
                uuid: observation.uuid,
                candidates: candidates
            )
        }
    }
}

extension [VNRecognizedTextObservation] {
    func toOCRTextObservations() -> [OCRTextObservation] {
        compactMap { observation in
            let candidates = observation.topCandidates(3).map {
                OCRRecognizedText(string: $0.string, confidence: $0.confidence)
            }
            return OCRTextObservation(box: observation.boundingBox, uuid: observation.uuid, candidates: candidates)
        }
    }
}

extension OCRTextObservation {
    /// Vision uses normalized coordinates with the origin at the bottom left.
    fileprivate init?(box: CGRect, uuid: UUID, candidates: [OCRRecognizedText]) {
        guard let first = candidates.first else { return nil }
        self.init(
            topLeft: CGPoint(x: box.minX, y: box.maxY),
            topRight: CGPoint(x: box.maxX, y: box.maxY),
            bottomRight: CGPoint(x: box.maxX, y: box.minY),
            bottomLeft: CGPoint(x: box.minX, y: box.minY),
            uuid: uuid,
            confidence: first.confidence,
            topCandidates: candidates
        )
    }
}
