//
//  AutoSelection.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Debounces selection events and discards callbacks from superseded reads.
final class AutoSelection {
    // MARK: Internal

    func invalidate() {
        pending?.cancel()
        pending = nil
        current = nil
    }

    func schedule(after delay: TimeInterval, _ action: @escaping () -> ()) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pending = nil
            action()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func read(
        using workflow: SelectionWorkflow,
        onStartMonitoringKeyboard: @escaping @MainActor () -> (),
        completion: @escaping (SelectedTextSnapshot?) -> ()
    ) {
        let request = Request()
        current = request
        let context = workflow.contextProvider
        let pid = context?.frontmostApplication?.processIdentifier
        // Only this owner retains the request. Invalidation also reaches in-flight copy fallbacks.
        let isCurrent = { [weak request] in
            request != nil && pid != nil && context?.frontmostApplication?.processIdentifier == pid
        }
        workflow.getSelectedTextSnapshot(isAutomatic: true, isCurrent: isCurrent, onStartMonitoringKeyboard: {
            guard isCurrent() else { return }
            onStartMonitoringKeyboard()
        }) { snapshot in
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                completion(snapshot)
            }
        }
    }

    // MARK: Private

    private final class Request {}

    private var current: Request?
    private var pending: DispatchWorkItem?
}
