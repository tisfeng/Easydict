//
//  LLMCLICoreTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/11.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

@Suite("LLMCLICore", .serialized)
struct LLMCLICoreTests {
    @Test("CLIEnvironment extracts NUL-delimited login shell variables and filters allowed keys on merge")
    func environmentExtractionAndMerge() {
        var payload = Data("noise\n\(CLIEnvironment.beginMarker)".utf8)
        payload.append(Data("PATH=/opt/homebrew/bin:/usr/bin\0TOKEN=shell-token\0IGNORED=secret\0".utf8))
        payload.append(Data([0xFF, 0xFE, 0x00]))
        payload.append(Data(CLIEnvironment.endMarker.utf8))

        let extracted = CLIEnvironment.extractEnvironment(from: payload)
        #expect(extracted == [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "TOKEN": "shell-token",
            "IGNORED": "secret",
        ])

        let merged = CLIEnvironment.merge(
            inherited: ["PATH": "/custom/bin:/usr/bin", "TOKEN": ""],
            loginShell: extracted,
            allowedKeys: ["PATH", "TOKEN"]
        )
        #expect(merged["PATH"] == "/custom/bin:/usr/bin:/opt/homebrew/bin")
        #expect(merged["TOKEN"] == "")
        #expect(merged["IGNORED"] == nil)
    }

    @Test("CLIReasoningEffort strips retired minimal/default and resolves lowest supported tier")
    func reasoningEffortNormalizationAndFallback() {
        let normalized = CLIReasoningEffort.normalizedEfforts(["minimal", "high", "low", "default", "low"])
        #expect(normalized == ["low", "high"])
        #expect(CLIReasoningEffort.resolvedEffort(saved: "minimal", supported: normalized) == "low")
        #expect(CLIReasoningEffort.resolvedEffort(saved: "high", supported: normalized) == "high")
        #expect(CLIReasoningEffort.resolvedEffort(saved: "low", supported: []) == nil)
    }

    @Test("CLIModelCatalogStore resolves alias IDs after refresh")
    func catalogStoreResolvesAliases() async {
        // Point cacheURL at a non-writable path so background saveCache fails harmlessly with no disk cleanup race.
        let cacheURL = URL(fileURLWithPath: "/dev/null/easydict-cli-catalog-\(UUID().uuidString).json")

        let store = CLIModelCatalogStore(
            providerID: "test-cli",
            cacheURL: cacheURL,
            fallbackModels: [CLIModel(id: "sonnet", supportedReasoningEfforts: ["low", "high"], isDefault: true)],
            fetcher: {
                CLIModelCatalogSnapshot(
                    models: [
                        CLIModel(
                            id: "sonnet",
                            aliases: ["claude-sonnet-5-5"],
                            supportedReasoningEfforts: ["low", "medium", "high"],
                            isDefault: true
                        ),
                    ],
                    defaultModelID: "sonnet"
                )
            },
            isEnabled: { true }
        )

        await store.refresh()
        #expect(store.model(for: "sonnet")?.supportedReasoningEfforts == ["low", "medium", "high"])
        #expect(store.model(for: "claude-sonnet-5-5")?.id == "sonnet")
    }

    @Test("CLIStreamBridge cancels prior request and ignores stale usage")
    func streamBridgeCancelsSupersededRequest() async {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var cancelledFirst = false
            var recordedUsages: [String] = []
        }

        let bridge = CLIStreamBridge()
        let state = State()
        let firstYielded = AsyncStream<()>.makeStream()

        let firstStream = bridge.makeStream(
            run: { yield in
                yield("first")
                firstYielded.continuation.yield(())
                firstYielded.continuation.finish()
                try await Task.sleep(for: .seconds(2))
                return "usage-1"
            },
            onCancel: {
                state.lock.withLock { state.cancelledFirst = true }
            },
            onUsage: { usage in
                guard let usage else { return }
                state.lock.withLock { state.recordedUsages.append(usage) }
            }
        )

        for await _ in firstYielded.stream { break }

        let secondStream = bridge.makeStream(
            run: { yield in
                yield("second")
                return "usage-2"
            },
            onCancel: {},
            onUsage: { usage in
                guard let usage else { return }
                state.lock.withLock { state.recordedUsages.append(usage) }
            }
        )

        var secondChunks: [String] = []
        do {
            for try await chunk in secondStream {
                secondChunks.append(chunk)
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        do {
            for try await _ in firstStream {}
        } catch {
            #expect(error is CancellationError)
        }

        #expect(secondChunks == ["second"])
        #expect(state.lock.withLock { state.cancelledFirst })
        #expect(state.lock.withLock { state.recordedUsages } == ["usage-2"])
    }
}
