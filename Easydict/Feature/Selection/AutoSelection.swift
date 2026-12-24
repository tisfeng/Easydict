//
//  AutoSelection.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Debounces selection events and discards callbacks from superseded reads.
final class AutoSelection {
    // MARK: Internal

    func invalidate() {
        pending?.cancel()
        pending = nil
        generation &+= 1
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
        generation &+= 1
        let token = generation
        workflow.getSelectedTextSnapshot(onStartMonitoringKeyboard: { [weak self] in
            guard self?.generation == token else { return }
            onStartMonitoringKeyboard()
        }) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard self?.generation == token else { return }
                completion(snapshot)
            }
        }
    }

    // MARK: Private

    private var generation: UInt = 0
    private var pending: DispatchWorkItem?
}
