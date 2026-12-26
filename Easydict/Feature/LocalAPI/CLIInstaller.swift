//
//  CLIInstaller.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Foundation

// MARK: - CLIInstallStatus

enum CLIInstallStatus: Equatable {
    case binaryMissing
    case notInstalled
    case installed
    case installedElsewhere
    case conflictWithFile
}

// MARK: - CLIInstallError

enum CLIInstallError: LocalizedError {
    case binaryMissing
    case regularFileExists(String)
    case operationFailed(String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .binaryMissing:
            String(localized: "setting.cli.error.binary_missing")
        case let .regularFileExists(path):
            String(format: String(localized: "setting.cli.error.regular_file_exists"), path)
        case let .operationFailed(message):
            message
        }
    }
}

// MARK: - CLIInstaller

/// Manages symlinking the bundled `easydict` CLI binary into `/usr/local/bin/easydict`.
final class CLIInstaller: ObservableObject {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    @MainActor static let shared = CLIInstaller()

    @MainActor @Published private(set) var status = CLIInstaller.currentStatus()

    @MainActor
    var canChange: Bool {
        !isUpdating && status != .binaryMissing && status != .conflictWithFile
    }

    @MainActor
    func refresh() {
        status = Self.currentStatus()
        if status == .installed {
            ensureAliasIfWritable()
        }
    }

    @MainActor
    func setEnabled(_ enabled: Bool) async throws {
        guard canChange else { return }
        isUpdating = true
        defer {
            refresh()
            isUpdating = false
        }

        // Keep both the authorization dialog and synchronous process wait off the main thread.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(), Error>) in
            DispatchQueue.global().async(qos: .default, flags: .enforceQoS) {
                continuation.resume(with: Result {
                    if enabled {
                        try Self.install()
                    } else {
                        try Self.uninstall()
                    }
                })
            }
        }
    }

    // MARK: Private

    private static let linkPath = "/usr/local/bin/easydict"
    private static let aliasLinkPath = "/usr/local/bin/edict"

    private static let authorizationScript = """
    on run argv
        try
            do shell script (item 1 of argv) with administrator privileges
        on error messageText number errorNumber
            if errorNumber is -128 or errorNumber is -60006 then return "cancelled"
            error messageText number errorNumber
        end try
    end run
    """

    private static var bundledCLIURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/easydict-cli")
    }

    @MainActor @Published private var isUpdating = false
    @MainActor private var isEnsuringAlias = false

    private static func currentStatus() -> CLIInstallStatus {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            return .binaryMissing
        }

        guard let destination = try? fm.destinationOfSymbolicLink(atPath: linkPath) else {
            return fm.fileExists(atPath: linkPath) ? .conflictWithFile : .notInstalled
        }
        if destination == bundledCLIURL.path {
            return .installed
        }
        guard isCLIPath(destination) else { return .conflictWithFile }
        return .installedElsewhere
    }

    /// Creates or updates `/usr/local/bin/easydict` (and optional short alias `/usr/local/bin/edict`)
    /// pointing to the bundled binary. Refuses to overwrite non-Easydict files or symlinks, and falls
    /// back to administrator authorization when `/usr/local/bin` is not writable.
    private static func install() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: bundledCLIURL.path) else {
            throw CLIInstallError.binaryMissing
        }

        let parentDir = (linkPath as NSString).deletingLastPathComponent
        var commands: [String] = []

        if let primaryCommand = try primaryInstallCommand(in: fm) {
            commands.append(primaryCommand)
        }
        if let aliasCommand = optionalAliasInstallCommand(in: fm) {
            commands.append(aliasCommand)
        }
        guard !commands.isEmpty else { return }

        let fullCommand = "/bin/mkdir -p \(shellQuoted(parentDir)) && " + commands.joined(separator: " && ")
        try run(fullCommand, in: parentDir)
    }

    private static func uninstall() throws {
        let fm = FileManager.default
        var commands: [String] = []

        for path in [linkPath, aliasLinkPath] {
            if let destination = try? fm.destinationOfSymbolicLink(atPath: path),
               destination == bundledCLIURL.path {
                commands.append(removalCommand(link: shellQuoted(path), destination: destination))
            }
        }
        guard !commands.isEmpty else { return }

        try run(
            commands.joined(separator: " && "),
            in: (linkPath as NSString).deletingLastPathComponent
        )
    }

    private static func primaryInstallCommand(in fm: FileManager) throws -> String? {
        let link = shellQuoted(linkPath)
        var steps: [String] = []
        if let previous = try? fm.destinationOfSymbolicLink(atPath: linkPath) {
            if previous == bundledCLIURL.path { return nil }
            guard isCLIPath(previous) else {
                throw CocoaError(.fileWriteFileExists)
            }
            steps.append(removalCommand(link: link, destination: previous))
        } else if fm.fileExists(atPath: linkPath) {
            throw CLIInstallError.regularFileExists(linkPath)
        }
        steps.append("[ ! -e \(link) ] && [ ! -L \(link) ] && /bin/ln -sh \(shellQuoted(bundledCLIURL.path)) \(link)")
        return steps.joined(separator: " && ")
    }

    /// Best-effort command for `/usr/local/bin/edict`: skips silently if occupied by another tool.
    private static func optionalAliasInstallCommand(in fm: FileManager) -> String? {
        let link = shellQuoted(aliasLinkPath)
        var steps: [String] = []
        if let previous = try? fm.destinationOfSymbolicLink(atPath: aliasLinkPath) {
            if previous == bundledCLIURL.path { return nil }
            guard isCLIPath(previous) else { return nil }
            steps.append(removalCommand(link: link, destination: previous))
        } else if fm.fileExists(atPath: aliasLinkPath) {
            return nil
        }
        steps.append("[ ! -e \(link) ] && [ ! -L \(link) ] && /bin/ln -sh \(shellQuoted(bundledCLIURL.path)) \(link)")
        return "{ ( \(steps.joined(separator: " && ")) ) || true; }"
    }

    private static func isCLIPath(_ path: String) -> Bool {
        // Also recognize links created by earlier CLI builds.
        path.hasSuffix(".app/Contents/MacOS/easydict-cli")
            || path.hasSuffix(".app/Contents/MacOS/EasydictCLI")
            || path.hasSuffix(".app/Contents/MacOS/easydict")
    }

    // Recheck after authorization, in the same process that removes the link.
    private static func removalCommand(link: String, destination: String) -> String {
        "[ -L \(link) ] && [ \"$(/usr/bin/readlink \(link))\" = \(shellQuoted(destination)) ] && /bin/unlink \(link)"
    }

    private static func run(_ command: String, in directory: String) throws {
        let process = Process()
        if FileManager.default.isWritableFile(atPath: directory) {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
        } else {
            // Keep authorization outside the app and pass the command as data, not AppleScript source.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", authorizationScript, command]
        }

        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            if message.isEmpty { throw CocoaError(.fileWriteUnknown) }
            throw CLIInstallError.operationFailed(message)
        }
        if message == "cancelled" { throw CocoaError(.userCancelled) }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    /// Opportunistically installs `/usr/local/bin/edict` for users upgrading from an earlier
    /// release that only linked `/usr/local/bin/easydict`, without prompting for admin privileges.
    @MainActor
    private func ensureAliasIfWritable() {
        guard !isUpdating, !isEnsuringAlias else { return }
        let parentDir = (Self.aliasLinkPath as NSString).deletingLastPathComponent
        guard FileManager.default.isWritableFile(atPath: parentDir) else { return }
        guard let aliasCommand = Self.optionalAliasInstallCommand(in: FileManager.default) else { return }

        isEnsuringAlias = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            try? Self.run(aliasCommand, in: parentDir)
            Task { @MainActor [weak self] in
                self?.isEnsuringAlias = false
            }
        }
    }
}
