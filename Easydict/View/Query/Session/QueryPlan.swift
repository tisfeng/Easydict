//
//  QueryPlan.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Resolve one ordered pass before starting any service. Reusing an OCR translation still
/// contributes to usage and first-result selection. Manually opened rows can run independently.
@MainActor
struct QueryPlan {
    // MARK: Lifecycle

    init(rows: [ResultRowState], reusing combined: QueryService?) {
        for row in rows {
            let service = row.service
            let reuse = service === combined
            let automatic = (service.enabledQuery || reuse) && service.enabledAutoQuery
                && !service.supportedQueryType().isEmpty
            if automatic {
                if first == nil { self.first = row }
                if reuse {
                    self.reused = row
                } else {
                    requests.append(row)
                }
            } else if combined != nil, !reuse, service.enabledQuery, row.isExpanded,
                      row.wasManuallyExpanded, !row.result.hasShowingResult {
                requests.append(row)
            }
        }
    }

    // MARK: Internal

    private(set) var first: ResultRowState?
    private(set) var reused: ResultRowState?
    private(set) var requests: [ResultRowState] = []
}
