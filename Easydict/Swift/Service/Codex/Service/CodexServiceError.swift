//
//  CodexServiceError.swift
//  Easydict
//
//  Created by Alfred on 2026/09/07.
//

import Foundation

// MARK: - CodexServiceError

/// Errors from the Codex service and its shared App Server.
enum CodexServiceError: Error, LocalizedError, Equatable {
    case isolationFailed
    case timeout
    case invalidResponse
    case authenticationFailed
    case keychainUnavailable
    case loginRequired
    case unavailableImageModel
    case managedModeRetired

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .isolationFailed: String(localized: "service.codex_cli.isolation_failed")
        case .timeout: String(localized: "service.codex_cli.managed.timeout")
        case .invalidResponse: String(localized: "service.codex_cli.managed.invalid_response")
        case .authenticationFailed: String(localized: "service.codex_cli.managed.authentication_failed")
        case .keychainUnavailable: String(localized: "service.codex_cli.managed.keychain_unavailable")
        case .loginRequired: String(localized: "service.codex_cli.managed.login_required")
        case .unavailableImageModel: String(localized: "service.codex_cli.model_picker.image_model_unavailable")
        case .managedModeRetired: String(localized: "service.codex_cli.managed_retired.error")
        }
    }
}
