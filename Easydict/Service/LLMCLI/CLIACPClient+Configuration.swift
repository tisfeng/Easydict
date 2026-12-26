//
//  CLIACPClient+Configuration.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

extension CLIACPClient {
    enum ServerRequestReply {
        case result([String: Any])
        case error(code: Int, message: String)
    }

    struct Policy: Sendable {
        let queueLabel: String
        let serviceName: String
        let requireMessageID: Bool
        let strictProtocolVersion1: Bool
        let respondToServerRequest: @Sendable (String, [String: Any]) -> ServerRequestReply
        let mapRemoteError: @Sendable (Int?, String) -> Error
        let mapTerminationError: @Sendable (String) -> Error
        let makeUnexpectedToolUseError: @Sendable () -> Error
        let makeCLIError: @Sendable (String) -> Error
    }

    struct LaunchFingerprint: Equatable, Sendable {
        let binaryPath: String
        let modified: Date?
        let size: Int?
        let extraKey: [String]
        let authData: Data?
        let environment: [String: String]

        static func make(
            binaryPath: String,
            environment: [String: String],
            allowedKeys: [String],
            extraKey: [String] = [],
            authData: Data? = nil
        )
            -> LaunchFingerprint {
            let resolved = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath()
            let meta = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            var filtered: [String: String] = [:]
            for key in allowedKeys {
                if let value = environment[key] { filtered[key] = value }
            }
            return LaunchFingerprint(
                binaryPath: resolved.path,
                modified: meta?.contentModificationDate,
                size: meta?.fileSize,
                extraKey: extraKey,
                authData: authData,
                environment: filtered
            )
        }
    }

    struct LaunchConfig: Sendable {
        // MARK: Lifecycle

        init(
            fingerprint: LaunchFingerprint,
            makeSandbox: @escaping @Sendable () throws -> CLIACPSandbox,
            prepareSandbox: @escaping @Sendable (CLIACPSandbox) throws -> () = { _ in },
            configureProcess: @escaping @Sendable (Process, CLIACPSandbox) -> (),
            sessionNewMeta: @escaping @Sendable () -> [String: Any]? = { nil }
        ) {
            self.fingerprint = fingerprint
            self.makeSandbox = makeSandbox
            self.prepareSandbox = prepareSandbox
            self.configureProcess = configureProcess
            self.sessionNewMeta = sessionNewMeta
        }

        // MARK: Internal

        let fingerprint: LaunchFingerprint
        let makeSandbox: @Sendable () throws -> CLIACPSandbox
        let prepareSandbox: @Sendable (CLIACPSandbox) throws -> ()
        let configureProcess: @Sendable (Process, CLIACPSandbox) -> ()
        let sessionNewMeta: @Sendable () -> [String: Any]?
    }
}
