//
//  PasteboardSelectionCaptureTests.swift
//  EasydictTests
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import AXSwift
import Carbon
@testable import Easydict
import SelectedTextKit
import Testing

// MARK: - PasteboardSelectionCaptureTests

@Suite("Selection pasteboard race protection", .tags(.utilities, .unit))
struct PasteboardSelectionCaptureTests {
    @Test("Normal capture reads action output and restores original pasteboard content")
    @MainActor
    func normalCaptureRestoresOriginalContent() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 1_000_000,
            pollingTimeoutProvider: { 0.1 },
            physicalUserCopyActive: { false }
        )

        let text = await capture.captureText {
            pasteboard.clearContents()
            pasteboard.setString("SELECTED_TEXT", forType: .string)
        }

        #expect(text == "SELECTED_TEXT")
        #expect(pasteboard.string(forType: .string) == "OLD_CONTENT")
    }

    @Test("User Cmd+C during menu-copy polling preserves user clipboard instead of restoring old backup")
    @MainActor
    func userCopyDuringPollingPreservesNewContent() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 2_000_000,
            pollingTimeoutProvider: { 0.25 },
            physicalUserCopyActive: { false }
        )

        let userCopyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000)
            pasteboard.clearContents()
            pasteboard.setString("USER_NEW_COPY", forType: .string)
            capture.notifyUserCopyObserved()
        }

        // Menu action is a no-op (e.g. canvas/spreadsheet web app) while polling waits.
        let text = await capture.captureText {}
        await userCopyTask.value

        #expect(text == nil)
        #expect(pasteboard.string(forType: .string) == "USER_NEW_COPY")
    }

    @Test("Physical user copy key active before NSEvent delivery skips pasteboard restore")
    @MainActor
    func physicalUserCopyKeySkipsRestore() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 1_000_000,
            pollingTimeoutProvider: { 0.1 },
            physicalUserCopyActive: { true }
        )

        let text = await capture.captureText {
            pasteboard.clearContents()
            pasteboard.setString("USER_RACE_COPY", forType: .string)
        }

        #expect(text == nil)
        #expect(pasteboard.string(forType: .string) == "USER_RACE_COPY")
    }

    @Test("Empty pasteboard after action still restores original backup when no user copy happened")
    @MainActor
    func emptyPasteboardAfterActionRestoresBackup() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 1_000_000,
            pollingTimeoutProvider: { 0.03 },
            physicalUserCopyActive: { false }
        )

        let text = await capture.captureText {
            pasteboard.clearContents()
        }

        #expect(text == nil)
        #expect(pasteboard.string(forType: .string) == "OLD_CONTENT")
    }

    @Test("Overlapping force-copy captures serialize cleanly without corrupting pasteboard")
    @MainActor
    func overlappingCapturesSerializeWithoutCorruption() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 2_000_000,
            pollingTimeoutProvider: { 0.2 },
            physicalUserCopyActive: { false }
        )

        let first = Task { @MainActor in
            await capture.captureText {
                // Slow/no-op first selection
            }
        }
        try? await Task.sleep(nanoseconds: 15_000_000)

        let second = Task { @MainActor in
            await capture.captureText {
                pasteboard.clearContents()
                pasteboard.setString("SECOND_SELECTION", forType: .string)
            }
        }

        let firstResult = await first.value
        let secondResult = await second.value

        #expect(firstResult == nil)
        #expect(secondResult == "SECOND_SELECTION")
        #expect(pasteboard.string(forType: .string) == "OLD_CONTENT")
    }

    @Test("External non-text pasteboard write (e.g. screenshot image) is preserved instead of overwritten")
    @MainActor
    func externalImageWriteIsNotOverwrittenByRestore() async {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("OLD_CONTENT", forType: .string)

        let capture = PasteboardSelectionCapture(
            pasteboard: pasteboard,
            pollingIntervalNanoseconds: 1_000_000,
            pollingTimeoutProvider: { 0.03 },
            physicalUserCopyActive: { false }
        )

        let pngMarker = Data([0x89, 0x50, 0x4E, 0x47])
        let text = await capture.captureText {
            pasteboard.clearContents()
            pasteboard.setData(pngMarker, forType: .png)
        }

        #expect(text == nil)
        #expect(pasteboard.data(forType: .png) == pngMarker)
        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test("PopButtonController only ignores Easydict's tagged simulated Cmd+C")
    func popButtonControllerDistinguishesSimulatedCopyFromUserCopy() throws {
        let controller = PopButtonController()

        let realCmdC = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "c",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_C)
            )
        )
        controller.lastEvent = realCmdC
        #expect(!controller.shouldIgnoreDismiss())
        #expect(
            PopButtonController.isUserCopyShortcutEvent(
                keyCode: UInt16(kVK_ANSI_C),
                modifierFlags: .command
            )
        )
        #expect(
            PopButtonController.isUserCopyShortcutEvent(
                keyCode: UInt16(kVK_ANSI_X),
                modifierFlags: .command
            )
        )
        #expect(
            !PopButtonController.isUserCopyShortcutEvent(
                keyCode: UInt16(kVK_ANSI_C),
                modifierFlags: [.command, .option]
            )
        )

        let cgEvent = try #require(
            CGEvent(
                keyboardEventSource: CGEventSource(stateID: .privateState),
                virtualKey: CGKeyCode(kVK_ANSI_C),
                keyDown: true
            )
        )
        cgEvent.flags = .maskCommand
        cgEvent.setIntegerValueField(
            .eventSourceUserData,
            value: PopButtonController.simulatedCopyEventUserData
        )
        let simulatedCmdC = try #require(NSEvent(cgEvent: cgEvent))
        controller.lastEvent = simulatedCmdC

        #expect(controller.shouldIgnoreDismiss())
    }

    @Test("SelectionCopy falls back to simulated key only on missing Copy menu item, not disabled Copy")
    func menuActionFallbackSkipsDisabledCopyMenuItem() {
        #expect(SelectionCopy.shouldFallbackToSimulatedKey(afterMenuActionError: AXError.noMenuItem))
        #expect(!SelectionCopy.shouldFallbackToSimulatedKey(afterMenuActionError: AXError.disabledMenuItem))
        #expect(!SelectionCopy.shouldFallbackToSimulatedKey(afterMenuActionError: AXError.apiDisabled))
    }
}
