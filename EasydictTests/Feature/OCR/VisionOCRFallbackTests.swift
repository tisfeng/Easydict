//
//  VisionOCRFallbackTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/29.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing
import Vision

// MARK: - VisionOCRFallbackTests

@Suite(.tags(.ocr, .unit))
struct VisionOCRFallbackTests {
    // MARK: Internal

    @available(macOS 26.0, *)
    @Test("An empty or failed fast attempt leaves accurate recognition running", arguments: [false, true])
    func lateAccurateResult(fastFails: Bool) async throws {
        let fallback = VisionOCRFallback(fastDelay: .zero, timeout: .seconds(5))
        let (signal, fast) = AsyncStream<()>.makeStream()
        let result = try await fallback.recognize { level in
            if level == .fast {
                fast.finish()
                if fastFails { throw QueryError.error(type: .api) }
                return []
            }
            for await _ in signal {}
            try Task.checkCancellation()
            return [Self.text]
        }
        #expect(result == [Self.text])
    }

    @available(macOS 26.0, *)
    @Test("A fast result can finish while accurate recognition is still blocked")
    func fastWins() async throws {
        let fallback = VisionOCRFallback(fastDelay: .zero, timeout: .seconds(5))
        let result = try await fallback.recognize { level in
            if level == .accurate { try await Task.sleep(for: .seconds(30)) }
            return [Self.text]
        }
        #expect(result == [Self.text])
    }

    @available(macOS 26.0, *)
    @Test("Only two empty attempts produce a no-text error", arguments: [false, true])
    func earlyFallback(accurateFails: Bool) async {
        let fallback = VisionOCRFallback(fastDelay: .seconds(5), timeout: .seconds(5))
        do {
            _ = try await fallback.recognize { level in
                if level == .accurate, accurateFails { throw QueryError.error(type: .api) }
                return []
            }
            Issue.record("Expected recognition to fail")
        } catch {
            #expect((error as? QueryError)?.type == (accurateFails ? .api : .noResult))
        }
    }

    @available(macOS 26.0, *)
    @Test("An empty fallback cannot mask the overall timeout")
    func timeout() async {
        let fallback = VisionOCRFallback(fastDelay: .zero, timeout: .milliseconds(100))
        do {
            _ = try await fallback.recognize { level in
                if level == .accurate { try await Task.sleep(for: .seconds(30)) }
                return []
            }
            Issue.record("Expected recognition to time out")
        } catch {
            #expect((error as? QueryError)?.type == .timeout)
        }
    }

    @available(macOS 26.0, *)
    @Test("Caller cancellation stops the pending request before fallback")
    func cancellation() async {
        let fallback = VisionOCRFallback(fastDelay: .seconds(5), timeout: .seconds(5))
        let (started, signal) = AsyncStream<()>.makeStream()
        let request = Task {
            try await fallback.recognize { level in
                #expect(level == .accurate)
                signal.finish()
                try await Task.sleep(for: .seconds(30))
                return []
            }
        }
        for await _ in started {}
        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    // MARK: Private

    private static let text = OCRTextObservation(
        topLeft: .zero, topRight: .zero, bottomRight: .zero, bottomLeft: .zero,
        uuid: UUID(), confidence: 1, topCandidates: [.init(string: "Hello", confidence: 1)]
    )
}
