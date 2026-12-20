//
//  DoubaoResponse.swift
//  Easydict
//
//  Created by Liaoworking on 2025/9/30.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

// MARK: - DoubaoStreamEvent

/// Represents a Doubao streaming event for SSE (Server-Sent Events) parsing
/// Only the delta field is used for extracting incremental translation text
struct DoubaoStreamEvent: Codable {
    /// The incremental translation text chunk
    let delta: String?
}

// MARK: - DoubaoErrorResponse

/// Keep the provider code for troubleshooting. The free-form message may repeat user input.
struct DoubaoErrorResponse: Decodable {
    struct Detail: Decodable {
        let code: String
    }

    let error: Detail

    var providerCode: String? {
        let code = error.code
        guard code.range(of: #"^[A-Za-z][A-Za-z0-9_.-]{0,95}\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return code
    }
}
