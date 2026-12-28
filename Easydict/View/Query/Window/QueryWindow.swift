//
//  QueryWindow.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Main windows activate Easydict. The two floating panels can receive keyboard input without
/// taking the source application's place in the macOS window cycle.
final class QueryWindow: NSPanel, NSWindowDelegate {
    // MARK: Lifecycle

    init(type: QueryWindowType) {
        self.windowType = type
        let frame = QueryWindowMetrics.shared.frame(for: type)
        self.controller = QueryViewController(windowType: type)
        self.titleBar = QueryTitleBar(frame: NSRect(x: 0, y: 0, width: frame.width, height: 30))
        var style: NSWindow.StyleMask = [.titled, .resizable, .miniaturizable, .closable]
        if type != .main { style.insert(.nonactivatingPanel) }
        super.init(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
        controller.baseQueryWindow = self
        contentViewController = controller
        setFrame(frame, display: false)
        applyColumnMinimum()
        isReleasedWhenClosed = false
        isFloatingPanel = type != .main
        hidesOnDeactivate = false
        if type != .main {
            collectionBehavior.formUnion([.transient, .ignoresCycle])
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                standardWindowButton(button)?.isHidden = true
            }
        }
        isMovableByWindowBackground = true
        level = .normal
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        delegate = self
        backgroundColor = NSColor(name: nil) { appearance in
            QueryColors.palette(for: appearance).window
        }
        titleBar.pinButton.isHidden = type == .main
        titleBar.menuActionBlock = { [weak controller] action in controller?.receiveTitlebarAction(action) }
        installTitleBar()
    }

    // MARK: Internal

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { windowType == .main }

    let windowType: QueryWindowType
    let controller: QueryViewController
    let titleBar: QueryTitleBar
    var resultGrowthAnchor: CGPoint?

    var isPinned = false {
        didSet {
            if isPinned { resultGrowthAnchor = nil }
            level = isPinned ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.utilityWindow))) : .normal
            titleBar.pin = isPinned
        }
    }

    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.2 }

    func windowDidBecomeKey(_ notification: Notification) {
        discardTask?.cancel()
        QueryWindowManager.shared.becameKey(self)
    }

    func windowDidResignKey(_ notification: Notification) {
        QueryWindowManager.shared.dismissIfUnpinned(self)
    }

    func windowWillClose(_ notification: Notification) {
        resultGrowthAnchor = nil
        controller.cancelAutoQuery()
    }

    func windowDidResize(_ notification: Notification) {
        QueryWindowMetrics.shared.save(self)
        controller.windowDidResize()
    }

    func windowDidMove(_ notification: Notification) {
        QueryWindowMetrics.shared.save(self)
    }

    /// Restore the saved outer frame before placement, growing from its top left if necessary.
    func applyColumnMinimum() {
        guard controller.table.sideBySide else { return }
        let saved = frame
        let minimum = CGSize(width: QueryWindowMetrics.shared.minimum.width * 2 + 10, height: 240)
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        minSize = minimum
        guard saved.width < minimum.width || saved.height < minimum.height else { return }
        let height = max(saved.height, minimum.height)
        var expanded = CGRect(
            x: saved.minX,
            y: saved.maxY - height,
            width: max(saved.width, minimum.width),
            height: height
        )
        if let screen = screen ?? QueryWindowGeometry.screen(for: saved) {
            expanded = QueryWindowGeometry.fitting(expanded, in: screen.visibleFrame)
        }
        setFrame(expanded, display: false)
    }

    func scheduleDocumentDiscard() {
        discardTask?.cancel()
        discardTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, !isVisible, !isPinned, !AppConfiguration.shared.keepPrevResultWhenEmpty else { return }
            controller.discardDictionaryWebViews()
        }
    }

    // MARK: Private

    private var discardTask: Task<(), Never>?

    private func installTitleBar() {
        // AppKit has changed the title container's index. It is the last sibling of the content view.
        guard let host = contentView?.superview?.subviews.last, host !== contentView else { return }
        titleBar.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(titleBar)
        NSLayoutConstraint.activate([
            titleBar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            titleBar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            titleBar.topAnchor.constraint(equalTo: host.topAnchor),
            titleBar.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }
}
