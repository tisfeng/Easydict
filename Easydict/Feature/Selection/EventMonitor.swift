//
//  EventMonitor.swift
//  Easydict
//
//  Created by tisfeng on 2025/03/19.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Carbon
import Foundation

extension CGEventFlags {
    /// Converts CGEventFlags into NSEvent modifier flags.
    fileprivate func toNSEventModifierFlags() -> NSEvent.ModifierFlags {
        var flags = NSEvent.ModifierFlags()
        if contains(.maskCommand) { flags.insert(.command) }
        if contains(.maskAlternate) { flags.insert(.option) }
        if contains(.maskShift) { flags.insert(.shift) }
        if contains(.maskControl) { flags.insert(.control) }
        if contains(.maskSecondaryFn) { flags.insert(.function) }
        return flags
    }
}

// MARK: - EventMonitor

/// Monitors user input events and provides selected text extraction.
final class EventMonitor {
    // MARK: Lifecycle

    private init() {
        self.eventMonitorEngine = EventMonitorEngine()
        self.highFrequencyEventMonitorEngine = EventMonitorEngine()
        self.eventTapMonitor = EventTapMonitor()
        self.selectionWorkflow = SelectionWorkflow()
        self.triggerEvaluator = TriggerEvaluator()
        self.popButtonController = PopButtonController()
        self.appContextProvider = AppContextProvider()
        self.systemUtility = SystemUtility.shared
        configureDependencies()
    }

    // MARK: Internal

    typealias SelectedTextBlock = (String) -> ()
    typealias VoidBlock = () -> ()
    typealias PointBlock = (CGPoint) -> ()

    static let shared = EventMonitor()

    var selectedText: String = ""
    var actionType: ActionType = .autoSelectQuery
    var selectTextType: SelectionMethod = .accessibility
    var triggerType: SelectionTrigger = []

    var frontmostApplication: NSRunningApplication?
    var startPoint: CGPoint = .zero
    var endPoint: CGPoint = .zero

    var isSelectedTextEditable: Bool = false

    var selectedTextBlock: SelectedTextBlock?
    var dismissPopButtonBlock: VoidBlock?
    var dismissFloatingWindows: VoidBlock?
    var onPointerLocation: PointBlock?
    weak var selectionWindow: NSPanel?
    var currentQueryWindow: (() -> NSWindow?)?

    var browserTabURLString: String? {
        appContextProvider.browserTabURLString
    }

    // MARK: Public API

    /// Fetches selected text using the active strategy pipeline.
    /// - Important: Completion is not guaranteed to be called on main thread.
    func getSelectedTextWithCompletion(_ completion: @escaping (String?) -> ()) {
        autoSelection.invalidate()
        selectionWorkflow.getSelectedTextSnapshot { [weak self] snapshot in
            guard let self else {
                completion(snapshot?.text)
                return
            }
            if let snapshot {
                selectTextType = snapshot.selectTextType
                isSelectedTextEditable = snapshot.isEditable
                handleSelectedText(snapshot.text)
            } else {
                isSelectedTextEditable = selectionWorkflow.isSelectedTextEditable
            }
            completion(snapshot?.text)
        }
    }

    /// Async Swift-only convenience.
    func getSelectedText() async -> String? {
        await selectionWorkflow.getSelectedText()
    }

    /// Clears transient pop-button monitors after the button opens a query window.
    func consumePopButtonActivation() {
        selectionEventScope = nil
        resetPopButtonState()
    }

    func addBothMonitor(_ isAutoSelectTextEnabled: Bool) {
        selectionEventScope = nil
        isAutoSelectTextMonitoringEnabled = isAutoSelectTextEnabled
        if isAutoSelectTextEnabled {
            autoSelection.invalidate()
        } else {
            forceDismissPopButton()
        }

        // Cursor updates belong to AppKit's tracking areas, not selection
        // gestures. Dismissing a window while its cursor is updating can
        // invalidate the cursor region again.
        let eventMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .keyDown,
            .keyUp,
            .flagsChanged,
            .leftMouseDragged,
        ]

        eventMonitorEngine.monitor(type: .both, mask: eventMask) { [weak self] event, scope in
            self?.handleMonitorEvent(event, scope: scope)
        }

        guard isAutoSelectTextEnabled, popButtonController.isPopButtonVisible else {
            stopHighFrequencyEventMonitor()
            return
        }
        startHighFrequencyEventMonitor()
    }

    func start() {
        eventMonitorEngine.start()
    }

    func stop() {
        selectionEventScope = nil
        eventMonitorEngine.stop()
        forceDismissPopButton()
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
    }

    /// Monitor local and global events.
    func startMonitor() {
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == kVK_Escape {
                logInfo("escape")
            }
            return event
        }
        addBothMonitor(AppConfiguration.shared.autoSelectText)
    }

    /// Only explicit selection requests should interrupt the user for permission.
    @MainActor
    func ensureSelectionAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        guard !isAccessibilityAlertPending else { return false }

        isAccessibilityAlertPending = true
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("menubar.selection_translate", comment: "")
        alert.informativeText = NSLocalizedString("selection.accessibility_required.description", comment: "")
        alert.addButton(withTitle: NSLocalizedString("common.open_system_settings", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("common.cancel", comment: ""))

        NSApp.activateApp()
        if alert.runModal() == .alertFirstButtonReturn {
            authorize()
        }

        // Hotkeys pressed during runModal can reach the main queue only after dismissal.
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) {
            self.isAccessibilityAlertPending = false
        }
        return false
    }

    func updateSelectedTextEditableState() {
        isSelectedTextEditable = systemUtility.isFocusedTextField()
    }

    // MARK: Private

    private enum Constants {
        static let highFrequencyEventMask: NSEvent.EventTypeMask = [.scrollWheel, .mouseMoved]
    }

    private let eventMonitorEngine: EventMonitorEngine
    private let highFrequencyEventMonitorEngine: EventMonitorEngine
    private let eventTapMonitor: EventTapMonitor
    private let selectionWorkflow: SelectionWorkflow
    private let triggerEvaluator: TriggerEvaluator
    private let popButtonController: PopButtonController
    private let appContextProvider: AppContextProvider
    private let systemUtility: SystemUtility

    @MainActor private var isAccessibilityAlertPending = false
    private var currentModifierFlags: NSEvent.ModifierFlags = []
    private var escapeKeyMonitor: Any?
    private var isAutoSelectTextMonitoringEnabled = false
    private let autoSelection = AutoSelection()
    private var selectionEventScope: EventScope?
    private var dragStartWindowOwnerPID: pid_t?
    private var applicationActivationObserver: NSObjectProtocol?
}

// MARK: - Private Implementation

extension EventMonitor {
    private func authorize() {
        logInfo("AuthorizeButton clicked")
        let urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func configureDependencies() {
        // Space switches can bypass input monitors. Keep the scope for click-to-activate drags.
        applicationActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.forceDismissPopButton()
        }

        eventTapMonitor.keyDownHandler = { [weak self] keyCode, flags in
            self?.handleEventTapKeyDown(keyCode: keyCode, flags: flags)
        }

        selectionWorkflow.contextProvider = appContextProvider
        selectionWorkflow.systemUtility = systemUtility
        selectionWorkflow.onStartMonitoringKeyboard = { [weak self] in
            guard AppConfiguration.shared.autoSelectText else { return }
            self?.eventTapMonitor.start()
        }

        triggerEvaluator.onTrigger = { [weak self] trigger in
            self?.triggerType = trigger
        }

        popButtonController.dismissHandler = { [weak self] in
            self?.dismissPopButton()
        }
    }

    private func handleMonitorEvent(_ event: NSEvent, scope: EventScope) {
        let eventStart = BuildConfig.isDebug ? CFAbsoluteTimeGetCurrent() : nil
        defer {
            if let eventStart {
                let elapsed = (CFAbsoluteTimeGetCurrent() - eventStart) * 1000
                if elapsed > 16 {
                    logInfo("Slow event handler: \(event.type.rawValue) took \(String(format: "%.1f", elapsed))ms")
                }
            }
        }

        popButtonController.lastEvent = event

        frontmostApplication = appContextProvider.frontmostApplication
        let mouseLocation = NSEvent.mouseLocation

        switch event.type {
        case .leftMouseUp:
            handleLeftMouseUp(at: mouseLocation)
        case .leftMouseDown:
            autoSelection.invalidate()
            selectionEventScope = scope
            dragStartWindowOwnerPID = scope == .global && isAutoSelectTextMonitoringEnabled
                ? windowOwnerPID(at: mouseLocation)
                : nil
            triggerEvaluator.updateRecordedEvents(event)
            handleLeftMouseDown(event, mouseLocation: mouseLocation)
        case .leftMouseDragged:
            triggerEvaluator.updateRecordedEvents(event)
            endPoint = mouseLocation
        case .rightMouseDown:
            autoSelection.invalidate()
            selectionEventScope = nil
            onPointerLocation?(mouseLocation)
        case .keyDown:
            handleKeyDown(event, scope: scope, mouseLocation: mouseLocation)
        case .keyUp:
            // Delayed Cmd+A selection reading may show the pop button before
            // key-up, so key-up must not fall through to the default dismissal
            // path.
            break
        case .flagsChanged:
            handleFlagsChanged(event, mouseLocation: mouseLocation)
        default:
            if popButtonController.isPopButtonVisible {
                dismissPopButton()
            }
        }
    }

    private func handleLeftMouseUp(at mouseLocation: CGPoint) {
        defer { dragStartWindowOwnerPID = nil }
        onPointerLocation?(mouseLocation)
        endPoint = mouseLocation
        if triggerEvaluator.checkIfLeftMouseDragged() {
            // System overlays can receive the drag without becoming the AX selection target.
            if let dragStartWindowOwnerPID,
               dragStartWindowOwnerPID != frontmostApplication?.processIdentifier {
                return
            }
            triggerType = .dragged
            let frontmostTriggerType = appContextProvider.frontmostAppTriggerType(
                forceGetSelectedTextType: AppConfiguration.shared.forceGetSelectedTextType
            )
            if frontmostTriggerType.contains(triggerType) {
                autoGetSelectedText()
            }
        }
    }

    private func handleKeyDown(_ event: NSEvent, scope: EventScope, mouseLocation: CGPoint) {
        onPointerLocation?(mouseLocation)
        // Cmd+A only requests a selection change in the frontmost app.
        // Handle it before the generic key-down dismissal path and read
        // the selection later.
        if handleSelectAllShortcut(event, scope: scope) {
            return
        }

        // Simulated Cmd+C must not cancel the selection request that sent it.
        if !popButtonController.shouldIgnoreDismiss() {
            autoSelection.invalidate()
            selectionEventScope = nil
        }

        if popButtonController.shouldDismissForKeyCombination(
            keyCode: Int(event.keyCode),
            modifierFlags: event.modifierFlags.union(currentModifierFlags)
        ) {
            forceDismissPopButton()
            return
        }

        if popButtonController.isPopButtonVisible {
            dismissPopButton()
        }
    }

    private func handleFlagsChanged(_ event: NSEvent, mouseLocation: CGPoint) {
        currentModifierFlags = event.modifierFlags
        onPointerLocation?(mouseLocation)
        if event.keyCode == kVK_Command || event.keyCode == kVK_RightCommand {
            triggerEvaluator.updateCommandKeyEvents(event)
            if triggerEvaluator.checkIfDoubleCommandEvents() {
                // A fast Command release can arrive before the delayed Cmd+A read.
                if popButtonController.isPopButtonVisible {
                    dismissPopButton()
                }
            }
        }
    }

    /// Routes Cmd+A through the delayed auto-selection workflow.
    ///
    /// The key-down event arrives before the frontmost app may finish updating
    /// its selection, so this method schedules selection reading for later.
    /// Returns `true` when Cmd+A is consumed, including repeat events that
    /// should neither reschedule selection reading nor dismiss the pop button.
    private func handleSelectAllShortcut(_ event: NSEvent, scope: EventScope) -> Bool {
        guard triggerEvaluator.isSelectAllShortcut(event, currentModifierFlags: currentModifierFlags)
        else { return false }
        guard !event.isARepeat else { return true }

        let frontmostTriggerType = appContextProvider.frontmostAppTriggerType(
            forceGetSelectedTextType: AppConfiguration.shared.forceGetSelectedTextType
        )
        guard frontmostTriggerType.contains(.selectAllShortcut) else {
            logInfo("Frontmost app trigger type does not contain select all shortcut")
            return false
        }

        guard enabledAutoSelectText() else { return false }
        guard systemUtility.canInsertText() else {
            logInfo("Focused element is not an editable text element, skip select all shortcut auto get selected text")
            return false
        }

        triggerType = .selectAllShortcut
        if popButtonController.isPopButtonVisible {
            dismissPopButton()
        }

        // Wait until the frontmost app applies Cmd+A; reading immediately can
        // capture the previous, empty, or partial selection.
        popButtonController.cancelDismissal()
        autoSelection.invalidate()
        selectionEventScope = scope
        scheduleSelection()

        return true
    }

    /// Handles temporary high-frequency input monitors while the pop button is visible.
    private func handleHighFrequencyMonitorEvent(_ event: NSEvent) {
        popButtonController.lastEvent = event

        switch event.type {
        case .mouseMoved:
            popButtonController.handleMouseMoved(in: selectionWindow)
        case .scrollWheel:
            popButtonController.handleScrollWheel(event)
        default:
            break
        }
    }

    private func handleLeftMouseDown(_ event: NSEvent, mouseLocation: CGPoint) {
        startPoint = mouseLocation
        onPointerLocation?(mouseLocation)
        dismissWindowsIfMouseLocationOutsideFloatingWindow(mouseLocation)

        if popButtonController.isPopButtonVisible, isMouseInPopButtonWindow(mouseLocation) {
            // Avoid dismissing the pop button before its click action fires.
            selectionEventScope = nil
            return
        }

        guard let scope = selectionEventScope, allowsAutoSelection(from: scope) else {
            selectionEventScope = nil
            dismissPopButton()
            return
        }

        let frontmostTriggerType = appContextProvider.frontmostAppTriggerType(
            forceGetSelectedTextType: AppConfiguration.shared.forceGetSelectedTextType
        )

        if event.clickCount == 2 {
            triggerType = .doubleClick
            if frontmostTriggerType.contains(triggerType) {
                scheduleSelection(0.2)
            }
        } else if event.clickCount == 3 {
            triggerType = .tripleClick
            if frontmostTriggerType.contains(triggerType) {
                scheduleSelection()
            }
        } else if event.modifierFlags.contains(.shift) {
            triggerType = .shift
            if frontmostTriggerType.contains(triggerType) {
                scheduleSelection()
            }
        } else {
            dismissPopButton()
        }
    }

    private func dismissWindowsIfMouseLocationOutsideFloatingWindow(_ mouseLocation: CGPoint) {
        guard let floatingWindow = currentQueryWindow?() else {
            dismissFloatingWindows?()
            return
        }

        // Use AppKit's own hit-testing (the window at the cursor point) rather than
        // manual `frame.contains` math. The latter misjudged on-window clicks as
        // "outside" on multi-display / scaled setups, dismissing the input window
        // mid-typing. `windowNumber(at:)` resolves the actual window under the
        // cursor in the same coordinate space as the event, regardless of display
        // arrangement or whether our (accessory) app is active.
        let windowNumberAtPoint = NSWindow.windowNumber(at: mouseLocation, belowWindowWithWindowNumber: 0)
        let clickedOnFloatingWindow = windowNumberAtPoint == floatingWindow.windowNumber

        if !clickedOnFloatingWindow {
            dismissFloatingWindows?()
        }
    }

    private func isMouseInPopButtonWindow(_ mouseLocation: CGPoint) -> Bool {
        guard let popButtonWindow = selectionWindow else { return false }
        let windowNumberAtPoint = NSWindow.windowNumber(at: mouseLocation, belowWindowWithWindowNumber: 0)
        return windowNumberAtPoint == popButtonWindow.windowNumber
    }

    private func windowOwnerPID(at mouseLocation: CGPoint) -> pid_t? {
        let windowNumber = NSWindow.windowNumber(at: mouseLocation, belowWindowWithWindowNumber: 0)
        guard windowNumber > 0, let windowID = CGWindowID(exactly: windowNumber) else { return nil }
        let options: CGWindowListOption = [.optionOnScreenAboveWindow, .optionIncludingWindow]
        let windows = CGWindowListCopyWindowInfo(options, windowID) as? [[String: Any]]
        guard let window = windows?.last, window[kCGWindowNumber as String] as? CGWindowID == windowID else {
            return nil
        }
        return window[kCGWindowOwnerPID as String] as? pid_t
    }

    /// Reads the current selection and updates the auto-query pop button state.
    private func autoGetSelectedText() {
        guard enabledAutoSelectText() else { return }
        guard let scope = selectionEventScope, allowsAutoSelection(from: scope) else { return }
        logInfo("auto get selected text")

        guard systemUtility.isFocusedSelectableTextElement() else {
            logInfo("Focused element is not selectable text element, skip auto get selected text")
            return
        }

        popButtonController.resetScrollState()
        actionType = .autoSelectQuery
        autoSelection.read(using: selectionWorkflow, onStartMonitoringKeyboard: { [weak self] in
            guard AppConfiguration.shared.autoSelectText else { return }
            self?.eventTapMonitor.start()
        }) { [weak self] snapshot in
            guard let self else { return }
            guard enabledAutoSelectText() else {
                forceDismissPopButton()
                return
            }
            if let snapshot {
                selectTextType = snapshot.selectTextType
                isSelectedTextEditable = snapshot.isEditable
            } else {
                isSelectedTextEditable = selectionWorkflow.isSelectedTextEditable
            }
            handleSelectedText(snapshot?.text)
        }
    }

    private func enabledAutoSelectText() -> Bool {
        let config = AppConfiguration.shared
        let enabled = config.autoSelectText && !config.disabledAutoSelect
        if !enabled {
            logInfo("disabled autoSelectText")
        }
        return enabled
    }

    // Nonactivating panels receive local events while another app remains frontmost.
    private func allowsAutoSelection(from scope: EventScope) -> Bool {
        let isCurrentApp = appContextProvider.frontmostApplication?.processIdentifier
            == NSRunningApplication.current.processIdentifier
        guard scope != .local || isCurrentApp else {
            logInfo("Skip local auto selection while an external app is frontmost")
            return false
        }
        return true
    }

    private func handleSelectedText(_ text: String?) {
        let trimmed = (text ?? "").removeInvisibleChar().trim()
        guard !trimmed.isEmpty else { return }
        let shouldShow = (actionType == .autoSelectQuery) && popButtonController.shouldShowAutoQueryIcon(for: trimmed)
        let updateUI = { [weak self] in
            guard let self else { return }
            guard enabledAutoSelectText(), shouldShow else {
                forceDismissPopButton()
                return
            }

            popButtonController.isPopButtonVisible = true
            startHighFrequencyEventMonitor()
            selectedText = trimmed
            popButtonController.cancelDismissal()
            selectedTextBlock?(trimmed)
        }

        if Thread.isMainThread {
            updateUI()
        } else {
            DispatchQueue.main.async(execute: updateUI)
        }
    }

    private func dismissPopButton() {
        guard !popButtonController.shouldIgnoreDismiss() else { return }
        forceDismissPopButton()
    }

    /// Handles CGEventTap key-down callbacks for global key combinations.
    private func handleEventTapKeyDown(keyCode: CGKeyCode, flags: CGEventFlags) {
        if popButtonController.shouldDismissForKeyCombination(
            keyCode: Int(keyCode), modifierFlags: flags.toNSEventModifierFlags()
        ) {
            forceDismissPopButton()
        } else {
            popButtonController.scheduleDismissal()
        }
    }

    /// Cancels pending selection work even before its pop button becomes visible.
    private func forceDismissPopButton() {
        let wasVisible = popButtonController.isPopButtonVisible
        resetPopButtonState()
        if wasVisible {
            dismissPopButtonBlock?()
        }
    }

    private func resetPopButtonState() {
        autoSelection.invalidate()
        popButtonController.cancelDismissal()
        popButtonController.isPopButtonVisible = false
        stopHighFrequencyEventMonitor()
        eventTapMonitor.stop()
    }

    private func scheduleSelection(_ delay: TimeInterval = 0.1) {
        autoSelection.schedule(after: delay) { [weak self] in
            self?.autoGetSelectedText()
        }
    }

    /// Starts monitoring mouse-moved and scroll-wheel events only while the pop button is visible.
    private func startHighFrequencyEventMonitor() {
        guard isAutoSelectTextMonitoringEnabled else { return }

        highFrequencyEventMonitorEngine
            .monitor(type: .both, mask: Constants.highFrequencyEventMask) { [weak self] event, _ in
                self?.handleHighFrequencyMonitorEvent(event)
            }
    }

    /// Stops the temporary high-frequency event monitors.
    private func stopHighFrequencyEventMonitor() {
        highFrequencyEventMonitorEngine.stop()
    }
}
