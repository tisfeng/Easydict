//
//  CLIInstaller.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - CLIInstallStatus

enum CLIInstallStatus: Equatable {
    case binaryMissing
    case notInstalled
    case installed(linkPath: String)
    case installedElsewhere(linkPath: String, targetPath: String)
    case conflictWithFile(linkPath: String)
}

// MARK: - CLIInstallError

enum CLIInstallError: LocalizedError {
    case binaryMissing
    case regularFileExists(String)
    case privilegedOperationFailed(String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .binaryMissing:
            String(localized: "setting.cli.error.binary_missing")
        case let .regularFileExists(path):
            String(localized: "setting.cli.error.regular_file_exists \(path)")
        case let .privilegedOperationFailed(message):
            message
        }
    }
}

// MARK: - CLIInstaller

/// Manages symlinking the bundled `easydict` CLI binary into `/usr/local/bin/easydict`.
enum CLIInstaller {
    // MARK: Internal

    static let defaultLinkPath = "/usr/local/bin/easydict"

    static var bundledCLIURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/easydict")
    }

    static var manualInstallCommand: String {
        "ln -sf \(shellQuoted(bundledCLIURL.path)) \(shellQuoted(defaultLinkPath))"
    }

    static func currentStatus(linkPath: String = defaultLinkPath) -> CLIInstallStatus {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            return .binaryMissing
        }

        let bundledResolved = bundledCLIURL.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: linkPath, isDirectory: &isDirectory)
        let destination = try? fm.destinationOfSymbolicLink(atPath: linkPath)

        guard exists || destination != nil else {
            return .notInstalled
        }

        if let destination {
            let resolvedDest = URL(
                fileURLWithPath: destination,
                relativeTo: URL(fileURLWithPath: linkPath).deletingLastPathComponent()
            ).resolvingSymlinksInPath().path
            if resolvedDest == bundledResolved {
                return .installed(linkPath: linkPath)
            }
            return .installedElsewhere(linkPath: linkPath, targetPath: resolvedDest)
        }

        return .conflictWithFile(linkPath: linkPath)
    }

    /// Creates or updates the `/usr/local/bin/easydict` symlink pointing to the bundled binary.
    /// Refuses to overwrite a non-symlink file or directory, and falls back to administrator
    /// authorization when `/usr/local/bin` is not writable.
    static func install(linkPath: String = defaultLinkPath) throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            throw CLIInstallError.binaryMissing
        }

        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: linkPath)) != nil
        if fm.fileExists(atPath: linkPath), !isSymlink {
            throw CLIInstallError.regularFileExists(linkPath)
        }

        let parentDir = (linkPath as NSString).deletingLastPathComponent
        if fm.isWritableFile(atPath: parentDir) {
            if isSymlink {
                try fm.removeItem(atPath: linkPath)
            }
            try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: bundledCLIURL.path)
            return
        }

        let command = "mkdir -p \(shellQuoted(parentDir)) && ln -sf \(shellQuoted(bundledCLIURL.path)) \(shellQuoted(linkPath))"
        try runPrivilegedShellScript(command)
    }

    /// Removes the `/usr/local/bin/easydict` symlink if it exists.
    static func uninstall(linkPath: String = defaultLinkPath) throws {
        let fm = FileManager.default
        let parentDir = (linkPath as NSString).deletingLastPathComponent
        if fm.isWritableFile(atPath: parentDir) {
            if fm.fileExists(atPath: linkPath) || (try? fm.destinationOfSymbolicLink(atPath: linkPath)) != nil {
                try fm.removeItem(atPath: linkPath)
            }
            return
        }

        let command = "rm -f \(shellQuoted(linkPath))"
        try runPrivilegedShellScript(command)
    }

    // MARK: Private

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func runPrivilegedShellScript(_ shellCommand: String) throws {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with administrator privileges"

        guard let script = NSAppleScript(source: source) else {
            throw CLIInstallError.privilegedOperationFailed("Failed to initialize AppleScript")
        }

        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let message = errorInfo[NSAppleScript.errorMessage] as? String
                ?? "Administrator authorization failed"
            throw CLIInstallError.privilegedOperationFailed(message)
        }
    }
}
