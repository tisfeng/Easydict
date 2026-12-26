//
//  QueryError+AbortError.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Vapor

// MARK: - Vapor AbortError

extension QueryError: AbortError {
    public var status: HTTPResponseStatus {
        .badRequest
    }

    public var reason: String {
        errorDescription ?? ""
    }
}
