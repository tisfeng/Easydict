//
//  QueryWindowManager.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Owns window lifetime and focus. Each panel owns its query session and can be shown
/// repeatedly without sharing requests or result cards with another panel.
@MainActor
final class QueryWindowManager {
    // MARK: Lifecycle

    private init() {
        let monitor = EventMonitor.shared
        monitor.currentQueryWindow = { [weak self] in self?.floatingWindow }
        monitor.dismissFloatingWindows = { [weak self] in
            guard let self else { return }
            for window in windows.values { dismissIfUnpinned(window) }
        }
        selection.onQuery = { [weak self] type, text, action in
            self?.showFloating(type, queryText: text, actionType: action)
        }
        selection.start()
        // A Space switch can activate another app without passing through the mouse monitor.
        self.activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberApplication() }
        }
    }

    // MARK: Internal

    enum CaptureAction {
        case translate
        case copy
        case preview
    }

    static let shared = QueryWindowManager()

    let placement = QueryWindowPlacement()
    let background = BackgroundQuery()

    var floatingWindow: QueryWindow? {
        for type in focusOrder {
            if let window = windows[type], window.isVisible { return window }
        }
        return nil
    }

    func window(with type: QueryWindowType) -> QueryWindow? {
        if let existing = windows[type] { return existing }
        guard type == .fixed || type == .mini else { return nil }
        let window = QueryWindow(type: type)
        windows[type] = window
        return window
    }

    func showMainWindowIfNeeded() {
        let hide = config.hideMainWindow
        NSApp.setActivationPolicy(hide ? .accessory : .regular)
        guard !hide else { return }
        let main = windows[.main] ?? QueryWindow(type: .main)
        if windows[.main] == nil {
            windows[.main] = main
            main.center()
        }
        main.makeKeyAndOrderFront(nil)
        becameKey(main)
    }

    func destroyMainWindow() {
        NSApp.setActivationPolicy(.accessory)
        focusOrder.removeAll { $0 == .main }
        windows.removeValue(forKey: .main)?.close()
    }

    func becameKey(_ window: QueryWindow) {
        focusOrder.removeAll { $0 == window.windowType }
        focusOrder.insert(window.windowType, at: 0)
    }

    func focus(_ window: QueryWindow) {
        rememberApplication()
        window.makeKeyAndOrderFront(nil)
        window.controller.focusInputTextView()
    }

    func updateWindowsTitlebarButtonsToolTip() {
        for window in windows.values { window.titleBar.updateShortcutButtonsToolTip() }
    }

    func showFloating(
        _ type: QueryWindowType, queryText text: String?, autoQuery: Bool? = nil, actionType action: ActionType,
        atTopLeftOf sourceScreen: NSScreen? = nil
    ) {
        guard let window = window(with: type) else { return }
        let location: CGPoint
        if let sourceScreen {
            placement.use(sourceScreen)
            location = QueryWindowGeometry.topLeft(sourceScreen.visibleFrame)
        } else {
            location = placement.topLeft(for: window, avoidingSelectionIcon: selection.iconVisible)
        }
        let isSelection = action == .autoSelectQuery || action == .shortcutQuery
        var query = text?.removeInvisibleChar().trim()
        if let value = query, !value.isEmpty {
            query = value.removeBooksExcerptInfo()
        } else if isSelection {
            query = config.keepPrevResultWhenEmpty ? nil : ""
        }
        if action == .invokeQuery { EventMonitor.shared.updateSelectedTextEditableState() }
        if !window.isPinned { window.isPinned = config.pinWindowWhenDisplayed }
        window.resultGrowthAnchor = nil
        guard let query else {
            present(window, at: location, allowingGrowth: false)
            return
        }

        selection.record(query, action: action)
        let controller = window.controller
        let shouldAutoQuery = autoQuery ?? config.autoQuerySelectedText
        let baseText = controller.session.committedInputText
        if config.enableAppendMode, isSelection, !baseText.trim().isEmpty, QueryURL.isAppURLInput(query) {
            if window.isPinned, window.isVisible {
                selection.dismissIcon()
                focus(window)
            } else {
                present(window, at: location, allowingGrowth: false)
            }
            return
        }
        let shouldAppend = config.enableAppendMode && isSelection && !query.isEmpty && !baseText.trim().isEmpty
        let shouldSkipReset = window.isPinned
            || (shouldAppend && window.isVisible && shouldAutoQuery)
        let targetText = shouldAppend ? QuerySession.combinePreviousText(baseText, with: query) : query

        if shouldSkipReset {
            selection.dismissIcon()
            controller.session.model.isAppendedQuery = shouldAppend
            controller.session.model.isReplacementInvalidated = false
            controller.updateQueryTextAndParagraphStyle(targetText, actionType: action)
            focus(window)
        } else {
            controller.reset()
            controller.session.model.isAppendedQuery = shouldAppend
            controller.session.model.isReplacementInvalidated = false
            let followsMouse = isSelection && !query.isEmpty && placement.followsMouse(type)
            if followsMouse, let screen = QueryWindowGeometry.mouseScreen {
                placement.use(screen)
                controller.updateQueryTextAndParagraphStyle(targetText, actionType: action)
            } else {
                controller.session.model.actionType = action
            }
            present(window, at: location, allowingGrowth: followsMouse)
            if !followsMouse { controller.updateQueryTextAndParagraphStyle(targetText, actionType: action) }
        }
        if shouldAutoQuery {
            controller.startQueryText(targetText, actionType: action)
        } else {
            if shouldAppend || !shouldSkipReset { controller.session.results.reset() }
            if !targetText.isEmpty { controller.session.detect() }
        }
        if config.autoCopySelectedText { query.copyToPasteboard() }
    }

    func inputTranslate() {
        rememberApplication()
        guard !Screenshot.shared.isTakingScreenshot else { return }
        toggle(config.shortcutSelectTranslateWindowType, clear: config.clearInput)
    }

    func showMiniFloatingWindow() {
        toggle(config.mouseSelectTranslateWindowType, clear: false)
    }

    func selectTextTranslate() {
        rememberApplication()
        selection.queryShortcut()
    }

    func capture(_ action: CaptureAction) {
        if action == .translate, let window = floatingWindow { dismissIfUnpinned(window) }
        rememberApplication()
        guard !Screenshot.shared.isTakingScreenshot else { return }
        Screenshot.shared.startCapture { [weak self] image, screen, point in
            guard let self, let image else { return }
            switch action {
            case .translate:
                showImage(image, action: .ocrQuery, screen: screen, point: point)
            case .copy:
                background.recognize(image, screen: screen, point: point)
            case .preview:
                Task {
                    do {
                        try await AppleOCREngine().showOCRWindow(image: image)
                    } catch {
                        logError("Failed to preview OCR: \(error)")
                    }
                }
            }
        }
    }

    func pasteboardTranslate(_ type: QueryWindowType) {
        let pasteboard = NSPasteboard.general
        if let image = pasteboard.image {
            showImage(image, action: .pasteboardOCR, screen: nil, point: .zero)
        } else if !pasteboard.string.isEmpty {
            showFloating(type, queryText: pasteboard.string, autoQuery: true, actionType: .pasteboardTranslate)
        }
    }

    func retry() {
        guard !Screenshot.shared.isTakingScreenshot, let window = floatingWindow,
              NSApp.keyWindow === window else { return }
        window.controller.session.retry(language: .auto)
    }

    func closeWindowOrExitScreenshot() {
        if Screenshot.shared.isTakingScreenshot {
            Screenshot.shared.finishCapture(nil)
        } else {
            closeFloatingWindow()
        }
    }

    func dismissIfUnpinned(_ window: QueryWindow) {
        if !window.isPinned, window.windowType != .main { close(window) }
    }

    func closeFloatingWindow() {
        if let window = floatingWindow { close(window) }
    }

    func close(_ window: QueryWindow) {
        guard window.isVisible, closing.insert(window.windowType).inserted else { return }
        defer { closing.remove(window.windowType) }
        // A resign-key dismissal must not take focus back from the incoming panel.
        let restoreFocus = window.isKeyWindow && !NSApp.isActive
        window.isPinned = false
        window.close()
        focusOrder.removeAll { $0 == window.windowType }
        if restoreFocus { activeLastFrontmostApplication() }
        window.scheduleDocumentDiscard()
    }

    func activeLastFrontmostApplication() {
        if let previous = lastApplication, !previous.isTerminated {
            previous.activate(options: [.activateAllWindows])
        }
        lastApplication = nil
    }

    // MARK: Private

    private let config = AppConfiguration.shared
    private lazy var selection = QuerySelection(placement: placement)
    private var windows: [QueryWindowType: QueryWindow] = [:]
    private var focusOrder: [QueryWindowType] = []
    private var closing: Set<QueryWindowType> = []
    private var lastApplication: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    private func rememberApplication() {
        let app = NSWorkspace.shared.frontmostApplication
        if app?.bundleIdentifier != Bundle.main.bundleIdentifier { lastApplication = app }
    }

    private func toggle(_ type: QueryWindowType, clear: Bool) {
        if let window = floatingWindow, window.windowType == type {
            close(window)
        } else {
            showFloating(type, queryText: clear ? "" : nil, actionType: .none)
        }
    }

    private func showImage(_ image: NSImage, action: ActionType, screen: NSScreen?, point: CGPoint) {
        let type = config.shortcutSelectTranslateWindowType
        guard let window = window(with: type) else { return }
        let target = placement.followsMouse(type) && !window.isPinned ? screen : nil
        if let target {
            window.resultGrowthAnchor = nil
            placement.use(target)
        }
        let preserveExistingAppendResults = config.enableAppendMode
            && !window.controller.session.committedInputText.trim().isEmpty
        if !preserveExistingAppendResults {
            window.controller.reset()
        }
        if screen != nil, window.isPinned, window.isVisible {
            focus(window)
        } else if let target {
            if config.pinWindowWhenDisplayed { window.isPinned = true }
            let top = CGPoint(x: point.x, y: min(point.y, target.visibleFrame.maxY))
            present(window, at: top, allowingGrowth: true)
        } else {
            showFloating(type, queryText: nil, actionType: action)
        }
        window.controller.startOCRImage(
            image, actionType: action, autoQuery: config.autoQueryOCRText, captureScreen: screen
        )
    }

    private func present(_ window: QueryWindow, at top: CGPoint, allowingGrowth: Bool) {
        selection.dismissIcon()
        rememberApplication()
        guard !Screenshot.shared.isTakingScreenshot else { return }
        placement.place(window, at: top, allowingGrowth: allowingGrowth)
        window.level = .modalPanel
        if let main = windows[.main], main !== window {
            main.controller.cancelAutoQuery()
            main.orderOut(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.controller.focusInputTextView()
        becameKey(window)
    }
}
