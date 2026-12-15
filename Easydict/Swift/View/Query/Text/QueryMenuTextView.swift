//
//  QueryMenuTextView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - QueryMenuTextView

/// The input field, dictionary labels and rendered translations share the same selection menu.
class QueryMenuTextView: NSTextView {
    // MARK: Internal

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, let text = selectedText()?.trim(), !text.isEmpty else { return menu }
        let item = NSMenuItem(
            title: NSLocalizedString("query_in_app", comment: "") + " \"" + text + "\"",
            action: #selector(queryInApp(_:)),
            keyEquivalent: ""
        )
        item.representedObject = text
        item.target = self
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        return menu
    }

    func selectedText() -> String? {
        guard let selection = selectedRanges.first?.rangeValue, let range = Range(selection, in: string) else {
            return nil
        }
        if range.isEmpty {
            // TextKit offsets are UTF-16. The tokenizer accepts character offsets.
            return string.word(at: string.distance(from: string.startIndex, to: range.lowerBound))
        }
        return String(string[range])
    }

    // MARK: Private

    @objc
    private func queryInApp(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String, let source = window as? EZBaseQueryWindow else { return }
        let manager = EZWindowManager.shared()
        let config = MyConfiguration.shared
        let current = source.windowType
        let other = current == config.mouseSelectTranslateWindowType
            ? config.shortcutSelectTranslateWindowType : config.mouseSelectTranslateWindowType
        if current == other {
            (source.contentViewController as? QueryViewController)?.startQueryText(text, actionType: .invokeQuery)
        } else {
            source.isPin = true
            if let destination = manager.window(with: other), destination.isPin {
                manager.orderFrontWindowAndFocusInputTextView(destination)
                (destination.contentViewController as? QueryViewController)?.startQueryText(
                    text,
                    actionType: .invokeQuery
                )
            } else {
                guard let screen = QueryWindowMetrics.shared.screen else { return }
                let topLeft = CGPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY + screen.frame.height)
                manager.showFloating(
                    other,
                    queryText: text,
                    actionType: .invokeQuery,
                    at: topLeft,
                    completionHandler: nil
                )
            }
        }
        AnalyticsService.logEvent(withName: "query_in_app", parameters: ["floating_window_type": current.rawValue])
    }
}

extension NSTextView {
    /// Measure the attributed content using an independent layout, leaving selection and scrolling intact.
    func measuredSize(width: CGFloat = .greatestFiniteMagnitude) -> NSSize {
        let inset = textContainerInset
        let available = width - inset.width * 2
        guard available > 0 else { return .zero }
        let container = NSTextContainer(containerSize: NSSize(width: available, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = textContainer?.lineFragmentPadding ?? 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage(attributedString: attributedString())
        storage.addLayoutManager(layout)
        return withExtendedLifetime(storage) {
            layout.ensureLayout(for: container)
            let size = layout.usedRect(for: container).size
            return NSSize(width: ceil(size.width) + 2 * inset.width, height: ceil(size.height) + 2 * inset.height)
        }
    }

    @objc(ez_getTextViewHeightDesignatedWidth:)
    func measuredHeight(width: CGFloat) -> CGFloat {
        measuredSize(width: width).height
    }
}
