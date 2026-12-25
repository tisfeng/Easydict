//
//  QueryError+AbortError.swift
//  Easydict
//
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
