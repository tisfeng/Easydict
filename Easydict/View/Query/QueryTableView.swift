//
//  QueryTableView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import WebKit

// MARK: - QueryTableView

/// Keep clicks inside dictionary entries available to WebKit on systems with table click selection.
final class QueryTableView: NSTableView {
    // MARK: Internal

    override func addGestureRecognizer(_ recognizer: NSGestureRecognizer) {
        super.addGestureRecognizer(recognizer)
        updateClickDelegates()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateClickDelegates()
    }

    override func layout() {
        super.layout()
        updateClickDelegates()
    }

    // MARK: Private

    private let delegates = NSMapTable<NSClickGestureRecognizer, WebClickDelegate>.weakToStrongObjects()

    private func updateClickDelegates() {
        guard #available(macOS 27, *) else { return }
        for case let click as NSClickGestureRecognizer in gestureRecognizers where click.numberOfClicksRequired == 1 {
            if let current = delegates.object(forKey: click), click.delegate === current { continue }
            let delegate = WebClickDelegate()
            delegate.original = click.delegate
            delegates.setObject(delegate, forKey: click)
            click.delegate = delegate
        }
    }
}

// MARK: - WebClickDelegate

private final class WebClickDelegate: NSObject, NSGestureRecognizerDelegate {
    weak var original: NSGestureRecognizerDelegate?

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original
    }

    func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        if let root = event.window?.contentView {
            var view = root.hitTest(root.convert(event.locationInWindow, from: nil))
            while let candidate = view, candidate !== recognizer.view {
                if candidate is WKWebView { return false }
                view = candidate.superview
            }
        }
        return original?.gestureRecognizer?(recognizer, shouldAttemptToRecognizeWith: event) ?? true
    }
}
