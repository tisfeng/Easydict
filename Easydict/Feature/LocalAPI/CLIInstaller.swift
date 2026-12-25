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
            String(format: String(localized: "setting.cli.error.regular_file_exists"), path)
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
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/EasydictCLI")
    }

    static var manualInstallCommand: String {
        let link = shellQuoted(defaultLinkPath)
        return "[ ! -e \(link) ] && [ ! -L \(link) ] && ln -sh \(shellQuoted(bundledCLIURL.path)) \(link)"
    }

    static func currentStatus(linkPath: String = defaultLinkPath) -> CLIInstallStatus {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            return .binaryMissing
        }

        guard let destination = try? fm.destinationOfSymbolicLink(atPath: linkPath) else {
            return fm.fileExists(atPath: linkPath) ? .conflictWithFile(linkPath: linkPath) : .notInstalled
        }
        if destination == bundledCLIURL.path {
            return .installed(linkPath: linkPath)
        }
        guard isCLIPath(destination) else { return .conflictWithFile(linkPath: linkPath) }
        return .installedElsewhere(linkPath: linkPath, targetPath: destination)
    }

    /// Creates or updates the `/usr/local/bin/easydict` symlink pointing to the bundled binary.
    /// Refuses to overwrite a non-symlink file or directory, and falls back to administrator
    /// authorization when `/usr/local/bin` is not writable.
    static func install(linkPath: String = defaultLinkPath) throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            throw CLIInstallError.binaryMissing
        }

        let parentDir = (linkPath as NSString).deletingLastPathComponent
        let link = shellQuoted(linkPath)
        var command = "/bin/mkdir -p \(shellQuoted(parentDir))"
        if let previous = try? fm.destinationOfSymbolicLink(atPath: linkPath) {
            if previous == bundledCLIURL.path { return }
            guard isCLIPath(previous) else {
                throw CocoaError(.fileWriteFileExists)
            }
            command += " && " + removalCommand(link: link, destination: previous)
        } else if fm.fileExists(atPath: linkPath) {
            throw CLIInstallError.regularFileExists(linkPath)
        }
        command += " && [ ! -e \(link) ] && [ ! -L \(link) ] && /bin/ln -sh \(shellQuoted(bundledCLIURL.path)) \(link)"
        try run(command, in: parentDir)
    }

    static func uninstall(linkPath: String = defaultLinkPath) throws {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath),
              destination == bundledCLIURL.path else { return }

        try run(
            removalCommand(link: shellQuoted(linkPath), destination: destination),
            in: (linkPath as NSString).deletingLastPathComponent
        )
    }

    // MARK: Private

    private static func isCLIPath(_ path: String) -> Bool {
        path.hasSuffix(".app/Contents/MacOS/EasydictCLI") || path.hasSuffix(".app/Contents/MacOS/easydict")
    }

    // Recheck after authorization, in the same process that removes the link.
    private static func removalCommand(link: String, destination: String) -> String {
        "[ -L \(link) ] && [ \"$(/usr/bin/readlink \(link))\" = \(shellQuoted(destination)) ] && /bin/unlink \(link)"
    }

    private static func run(_ command: String, in directory: String) throws {
        guard FileManager.default.isWritableFile(atPath: directory) else {
            try runPrivilegedShellScript(command)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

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
