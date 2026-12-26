//
//  QuerySelection.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Routes automatic selection through a nonactivating icon, and shortcut selection directly
/// to a query. Both routes preserve the selection metadata used for replacement and analytics.
@MainActor
final class QuerySelection {
    // MARK: Lifecycle

    init(placement: QueryWindowPlacement) {
        self.placement = placement
    }

    // MARK: Internal

    var onQuery: ((QueryWindowType, String?, ActionType) -> ())?

    var iconVisible: Bool { icon.isVisible }

    func start() {
        monitor.selectionWindow = icon
        monitor.onPointerLocation = { [weak self] point in self?.placement.lastPoint = point }
        monitor.selectedTextBlock = { [weak self] _ in self?.showIcon() }
        monitor.dismissPopButtonBlock = { [weak self] in self?.icon.orderOut(nil) }
        monitor.startMonitor()
    }

    func dismissIcon() {
        guard icon.isVisible else { return }
        monitor.consumePopButtonActivation()
        icon.orderOut(nil)
    }

    func queryShortcut() {
        guard monitor.ensureSelectionAccessibility(), !Screenshot.shared.isTakingScreenshot else { return }
        let type = AppConfiguration.shared.shortcutSelectTranslateWindowType
        monitor.actionType = .shortcutQuery
        monitor.getSelectedTextWithCompletion { [weak self] text in
            Task { @MainActor [weak self] in self?.onQuery?(type, text, .shortcutQuery) }
        }
    }

    func record(_ text: String, action: ActionType) {
        let app = monitor.frontmostApplication
        var event: [String: Any] = [
            "actionType": action.rawValue, "selectTextType": monitor.selectTextType.rawValue,
            "triggerType": monitor.triggerType.analyticsName,
            "textLength": AnalyticsService.textLengthRange(text),
            "appName": app?.localizedName ?? "", "bundleID": app?.bundleIdentifier ?? "",
        ]
        if let tab = monitor.browserTabURLString, !tab.isEmpty {
            event["host"] = URL(string: tab)?.host ?? tab
        }
        AnalyticsService.logEvent(withName: "getSelectedText", parameters: event)
    }

    // MARK: Private

    private let placement: QueryWindowPlacement
    private let monitor = EventMonitor.shared
    private lazy var icon = PopButtonWindow { [weak self] in
        guard let self else { return }
        let text = monitor.selectedText
        dismissIcon()
        onQuery?(AppConfiguration.shared.mouseSelectTranslateWindowType, text, .autoSelectQuery)
    }

    private func showIcon() {
        icon.level = .screenSaver
        icon.setFrameOrigin(placement.selectionIconOrigin(icon.frame.size))
        icon.orderFrontRegardless()
    }
}
