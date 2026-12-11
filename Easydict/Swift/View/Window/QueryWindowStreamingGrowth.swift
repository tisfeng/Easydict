//
//  QueryWindowStreamingGrowth.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import CoreGraphics
import Foundation

// MARK: - QueryWindowStreamingStage

/// Tracks the two-stage upward viewport growth for streaming query results.
@objc
enum QueryWindowStreamingStage: Int {
    case initial
    case first
    case second
}

// MARK: - QueryWindowStreamingGrowth

/// Calculates the usable viewport height below the top edge when streaming results overflow.
@objcMembers
final class QueryWindowStreamingGrowth: NSObject {
    // MARK: Lifecycle

    init(viewportHeight: CGFloat, stage: QueryWindowStreamingStage) {
        self.viewportHeight = viewportHeight
        self.stage = stage
    }

    // MARK: Internal

    /// Resulting height below the window top edge after evaluating streaming overflow.
    let viewportHeight: CGFloat

    /// Updated streaming growth stage after this layout pass.
    let stage: QueryWindowStreamingStage

    /// Advances the streaming growth stage (40% -> 70%) when overflow and viewport gain meet tolerance.
    static func calculate(
        contentHeight: CGFloat,
        availableHeight: CGFloat,
        visibleScreenHeight: CGFloat,
        maximumWindowHeight: CGFloat,
        stage: QueryWindowStreamingStage
    )
        -> QueryWindowStreamingGrowth {
        let tolerance = EZLayoutGeometryTolerance_0_5
        guard contentHeight - availableHeight >= tolerance, stage != .second else {
            return QueryWindowStreamingGrowth(viewportHeight: availableHeight, stage: stage)
        }

        let viewportLimit = min(visibleScreenHeight, maximumWindowHeight)
        let firstStageHeight = min(visibleScreenHeight * 0.4, viewportLimit)
        // Existing room for the first stage lets the next growth go directly to the second.
        let canUseFirstStage = stage == .initial && firstStageHeight - availableHeight >= tolerance
        let targetHeight = canUseFirstStage
            ? firstStageHeight
            : min(visibleScreenHeight * 0.7, viewportLimit)

        guard targetHeight - availableHeight >= tolerance else {
            return QueryWindowStreamingGrowth(viewportHeight: availableHeight, stage: stage)
        }

        return QueryWindowStreamingGrowth(
            viewportHeight: targetHeight,
            stage: canUseFirstStage ? .first : .second
        )
    }
}
