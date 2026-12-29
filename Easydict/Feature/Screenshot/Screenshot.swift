//
//  Screenshot.swift
//  Easydict
//
//  Created by tisfeng on 2025/3/12.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Screenshot

class Screenshot {
    // MARK: Public

    public static let shared = Screenshot()

    public private(set) var isTakingScreenshot = false

    public func startCapture(completion: @escaping (NSImage?, NSScreen?, CGPoint) -> ()) {
        if isTakingScreenshot {
            completion(nil, nil, .zero)
            return
        }

        let hasScreenCapturePermission = CGPreflightScreenCaptureAccess()
        if !hasScreenCapturePermission {
            if !hasRequestedPermission {
                hasRequestedPermission = true
                /**
                 This method will prompt to get screen capture access if not already granted only once.

                 If you trigger the prompt and the user `denies` it, you cannot bring up the prompt again - the user must manually enable it in System Preferences.
                 */
                CGRequestScreenCaptureAccess()
            } else {
                showScreenCapturePermissionAlert()
            }
            completion(nil, nil, .zero)
            return
        }

        isTakingScreenshot = true
        captureSessionID = UUID()
        pushCrosshairCursor()
        setupEventMonitor()
        showOverlayWindow(completion: completion)
    }

    // MARK: Internal

    var overlayWindows: [NSScreen: NSWindow] = [:]
    var overlayViewStates: [NSScreen: ScreenshotState] = [:]

    var eventMonitor: Any?
    let keyboardEventTap = ScreenshotKeyboardEventTap()
    var isKeyboardAvailable = true
    private(set) var captureSessionID: UUID?

    /// Work item for the delayed screenshot capture after pressing 'D' for preview.
    var previewScreenshotWorkItem: DispatchWorkItem?

    func finishCapture(_ image: NSImage?) {
        finishCapture(image, screen: nil, anchor: .zero)
    }

    /// Cancels the scheduled preview screenshot task, if any.
    func cancelPreviewScreenshotTimer() {
        previewScreenshotWorkItem?.cancel()
        previewScreenshotWorkItem = nil
    }

    /// Performs the actual screenshot operation asynchronously.
    /// - Parameters:
    ///   - screen: The screen to capture from.
    ///   - rect: The rectangle area to capture within the screen coordinates.
    ///   - dragEnd: The screen-local endpoint, or nil when reusing the previous rectangle.
    func performScreenshot(screen: NSScreen, rect: CGRect, dragEnd: CGPoint? = nil) {
        guard let sessionID = captureSessionID else { return }
        NSLog("Performing screenshot, screen frame: \(screen.frame), rect: \(rect)")

        // Convert the selection endpoint from overlay coordinates to AppKit screen coordinates.
        let localAnchor = dragEnd ?? CGPoint(x: rect.maxX, y: rect.maxY)
        let anchor = CGPoint(x: screen.frame.minX + localAnchor.x, y: screen.frame.maxY - localAnchor.y)

        // Reset the state for the specific screen to hide selection UI etc.
        overlayViewStates[screen]?.reset()

        // Save last screenshot rect and screen
        lastScreenshotRect = rect
        lastScreen = screen

        // Async dispatch to allow UI updates (state reset) before capturing
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard self.captureSessionID == sessionID else { return }
            let image = screen.takeScreenshot(rect: rect)
            // Finish the capture process with the result
            self.finishCapture(image, screen: screen, anchor: anchor)
        }
    }

    // MARK: Private

    /// Serial queue for off-main diagnostic PNG encoding, disk writes, and pruning.
    private static let diagnosticSaveQueue = DispatchQueue(
        label: "com.izual.Easydict.diagnostic-screenshot-save",
        qos: .utility
    )

    /// The completion handler passed from startCapture.
    private var captureCompletionHandler: ((NSImage?, NSScreen?, CGPoint) -> ())?

    /// Tracks whether the crosshair cursor is currently pushed onto the cursor stack.
    private var hasPushedCrosshairCursor = false

    /// Reapplies the crosshair cursor while capture is active.
    private var cursorTimer: Timer?

    private func finishCapture(_ image: NSImage?, screen: NSScreen?, anchor: CGPoint) {
        guard isTakingScreenshot else { return }
        cancelPreviewScreenshotTimer()
        captureSessionID = nil
        isTakingScreenshot = false
        popCrosshairCursor()

        let completion = captureCompletionHandler
        captureCompletionHandler = nil
        hideAllOverlayWindows()
        removeEventMonitor()
        overlayViewStates.removeAll()

        // Result windows may activate the app; no old capture cleanup runs after them.
        completion?(image, screen, anchor)

        if let cgImage = image?.toCGImage(), let imageSize = image?.size {
            let directory = AppPathManager.current.ocrImageDirectory
            Self.diagnosticSaveQueue.async {
                let copy = NSImage(cgImage: cgImage, size: imageSize)
                Self.saveDiagnosticScreenshot(copy, in: directory)
            }
        }
    }

    /// Applies the crosshair cursor immediately.
    private func updateCrosshairCursor() {
        NSCursor.crosshair.set()
    }

    /// Keeps the crosshair visible for the whole capture.
    ///
    /// Covering the frontmost app's window makes that app reset the cursor to the arrow at an unpredictable time.
    /// macOS sends no notification for cursor changes, so the crosshair is set repeatedly.
    private func startMaintainingCrosshairCursor() {
        let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            self?.updateCrosshairCursor()
        }
        // Common modes keep the timer running while a selection is dragged.
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer
    }

    private func pushCrosshairCursor() {
        guard !hasPushedCrosshairCursor else { return }
        let canSetCursorInBackground = BackgroundCursor.setEnabled(true)
        NSCursor.crosshair.push()
        updateCrosshairCursor()
        hasPushedCrosshairCursor = true
        if canSetCursorInBackground {
            startMaintainingCrosshairCursor()
        }
    }

    /// Pops the crosshair cursor from the cursor stack after capture finishes.
    private func popCrosshairCursor() {
        guard hasPushedCrosshairCursor else { return }
        cursorTimer?.invalidate()
        cursorTimer = nil
        NSCursor.pop()
        BackgroundCursor.setEnabled(false)
        hasPushedCrosshairCursor = false
    }

    private func showOverlayWindow(completion: @escaping (NSImage?, NSScreen?, CGPoint) -> ()) {
        // Store the completion handler
        captureCompletionHandler = completion

        overlayViewStates.removeAll()
        hideAllOverlayWindows()

        for screen in NSScreen.screens {
            createOverlayWindow(for: screen)
        }
    }

    private func createOverlayWindow(for screen: NSScreen) {
        let window = ScreenshotOverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        window.level = .screenSaver
        window.acceptsMouseMovedEvents = true
        window.backgroundColor = .clear
        window.isOpaque = false
        // Keep the full-screen snapshot stationary when the panel appears or disappears.
        window.animationBehavior = .none
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let state = ScreenshotState(screen: screen)
        state.isKeyboardAvailable = isKeyboardAvailable
        let contentView = ScreenshotOverlayView(state: state)
        let hostingView = ScreenshotOverlayHostingView(rootView: contentView.appLanguage())
        hostingView.onMouseMoved = { [weak state] in state?.handleMouseMoved() }
        window.contentView = hostingView
        if let contentView = window.contentView {
            window.invalidateCursorRects(for: contentView)
        }

        overlayWindows[screen] = window
        overlayViewStates[screen] = state
        window.orderFrontRegardless()
    }

    private func hideAllOverlayWindows() {
        for (_, window) in overlayWindows {
            window.orderOut(nil)
        }
        overlayWindows.removeAll()
    }
}

extension Screenshot {
    /// Saves a screenshot before pruning the oldest diagnostic captures.
    static func saveDiagnosticScreenshot(_ image: NSImage, in directory: URL) {
        let prefix = "snip_image"
        let timestamp = String.fileTimestampFormatter(includingMilliseconds: true).string(from: .now)
        let filename = "\(prefix)_\(timestamp)"
        let fileManager = FileManager.default
        var file = directory.appendingPathComponent("\(filename).png")
        if fileManager.fileExists(atPath: file.path) {
            file = directory.appendingPathComponent("\(filename)_\(UUID().uuidString).png")
        }
        guard image.write(to: file, using: .png) else { return }

        do {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
            let files = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )
            let screenshots = try files.compactMap { url -> (url: URL, modifiedAt: Date)? in
                let name = url.lastPathComponent
                // Count the single image left by older versions in the same retention limit.
                guard name == "\(prefix).png" || (name.hasPrefix("\(prefix)_") && url.pathExtension == "png") else {
                    return nil
                }
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }.sorted {
                ($0.modifiedAt, $0.url.lastPathComponent) > ($1.modifiedAt, $1.url.lastPathComponent)
            }

            for screenshot in screenshots.dropFirst(5) {
                try fileManager.removeItem(at: screenshot.url)
            }
        } catch {
            logError("Failed to prune diagnostic screenshots: \(error)")
        }
    }
}

// MARK: - BackgroundCursor

/// Lets the app change the cursor while another app stays active.
///
/// The overlay never activates Easydict, and macOS ignores `NSCursor` changes from inactive apps.
/// No public API lifts that limit. If the private symbols are missing, the cursor keeps its default behavior.
private enum BackgroundCursor {
    // MARK: Internal

    /// Returns whether macOS accepted the change.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        guard let mainConnection, let setProperty else { return false }
        let connection = mainConnection()
        let value: CFBoolean = enabled ? kCFBooleanTrue : kCFBooleanFalse
        let result = setProperty(connection, connection, "SetsCursorInBackground" as CFString, value)
        if result != 0 {
            logError("Failed to update background cursor access: \(result)")
        }
        return result == 0
    }

    // MARK: Private

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    private static let mainConnection: MainConnection? = resolve("CGSMainConnectionID")
    private static let setProperty: SetProperty? = resolve("CGSSetConnectionProperty")

    private static func resolve<Function>(_ symbol: String) -> Function? {
        // RTLD_DEFAULT searches CoreGraphics, which AppKit already links.
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol) else { return nil }
        return unsafeBitCast(address, to: Function.self)
    }
}

// MARK: - ScreenshotOverlayWindow

/// Receives screenshot mouse input while preserving the frontmost application.
final class ScreenshotOverlayWindow: NSPanel {
    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }
}
