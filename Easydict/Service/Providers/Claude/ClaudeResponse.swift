//
//  ClaudeResponse.swift
//  Easydict
//
//  Created by zkbkb on 2026/4/1.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - ClaudeStreamDelta

/// Contains text from content blocks or a stop reason from a message delta.
struct ClaudeStreamDelta: Codable {
    // MARK: - DeltaContent

    struct DeltaContent: Codable {
        enum CodingKeys: String, CodingKey {
            case text
            case stopReason = "stop_reason"
        }

        let text: String?
        let stopReason: String?
    }

    let type: String
    let index: Int?
    let delta: DeltaContent?
}

// MARK: - ClaudeStreamError

/// Represents an `error` SSE event from the Anthropic Messages API.
struct ClaudeStreamError: Codable {
    // MARK: - ErrorDetail

    struct ErrorDetail: Codable {
        let type: String
        let message: String
    }

    let type: String
    let error: ErrorDetail
}
