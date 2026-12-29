//
//  OCRQRCodeTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/9/23.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
@testable import Easydict
import Testing

// MARK: - OCRQRCodeTests

/// Tests for QR code payload recognition in `AppleOCREngine`.
@Suite("Apple OCR Engine QR Code Tests", .tags(.ocr, .integration))
struct OCRQRCodeTests {
    // MARK: Internal

    let ocrEngine = AppleOCREngine()

    @Test("QR-only OCR returns the decoded payload")
    func testQRCodeOnlyOCR() async throws {
        let payload = "https://github.com/tisfeng/Easydict/issues/967"
        let result = try await ocrEngine.recognizeText(
            image: try makeOCRImage(qrPayloads: [payload]),
            language: .english
        )
        #expect(result.texts.filter { $0 == payload }.count == 1)
        #expect(result.mergedText.components(separatedBy: "\n").contains(payload))
    }

    @Test("OCR appends a QR payload after recognized text")
    func testTextAndQRCodeOCR() async throws {
        let visibleText = "Easydict mixed OCR", payload = "easydict://qr/mixed-content"
        let result = try await ocrEngine.recognizeText(
            image: try makeOCRImage(text: visibleText, qrPayloads: [payload]),
            language: .english
        )
        let observations = try #require(result.raw as? [OCRTextObservation])
        let recognized = try #require(observations.first?.firstText)
        #expect(!recognized.isEmpty)
        #expect(result.mergedText.contains(recognized))
        #expect(result.mergedText.hasSuffix(payload))
        #expect(result.texts.last == payload)
    }

    @Test("OCR keeps multiple QR payloads and removes duplicates")
    func testMultipleAndDuplicateQRCodes() async throws {
        let first = "https://easydict.app/first", second = "https://easydict.app/second"
        let result = try await ocrEngine.recognizeText(
            image: try makeOCRImage(qrPayloads: [first, first, second]),
            language: .english
        )
        #expect(result.texts.filter { $0 == first }.count == 1)
        #expect(result.texts.filter { $0 == second }.count == 1)
    }

    @Test("OCR without QR codes preserves the recognized text")
    func testOCRWithoutQRCode() async throws {
        let result = try await ocrEngine.recognizeText(
            image: try makeOCRImage(text: "Hello", qrPayloads: []),
            language: .english
        )
        let observations = try #require(result.raw as? [OCRTextObservation])
        let recognized = try #require(observations.first?.firstText)
        #expect(!recognized.isEmpty)
        #expect(result.mergedText == recognized)
    }

    // MARK: Private

    private func makeOCRImage(text: String? = nil, qrPayloads: [String]) throws -> NSImage {
        let qrSide: CGFloat = 320, spacing: CGFloat = 48, textWidth: CGFloat = text == nil ? 0 : 620
        let size = NSSize(width: max(640, 80 + textWidth + CGFloat(qrPayloads.count) * (qrSide + spacing)), height: 480)
        let qrImages = try qrPayloads.map { try makeQRCodeImage(payload: $0, side: qrSide) }

        return NSImage(size: size, flipped: false) { imageRect in
            NSColor.white.setFill(); imageRect.fill()
            if let text {
                NSString(string: text).draw(
                    in: NSRect(x: 40, y: 180, width: textWidth - 40, height: 120),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 52, weight: .medium),
                        .foregroundColor: NSColor.black,
                    ]
                )
            }
            for (index, qrImage) in qrImages.enumerated() {
                qrImage.draw(
                    in: NSRect(
                        x: 40 + textWidth + CGFloat(index) * (qrSide + spacing),
                        y: 80,
                        width: qrSide,
                        height: qrSide
                    ),
                    from: .zero, operation: .copy, fraction: 1, respectFlipped: false,
                    hints: [.interpolation: NSImageInterpolation.none]
                )
            }
            return true
        }
    }

    private func makeQRCodeImage(payload: String, side: CGFloat) throws -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        let output = try #require(filter.outputImage)
        let scale = floor(side / output.extent.width)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let cgImage = try #require(context.createCGImage(
            output.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
            from: output.extent.applying(CGAffineTransform(scaleX: scale, y: scale))
        ))
        return NSImage(cgImage: cgImage, size: NSSize(width: side, height: side))
    }
}
