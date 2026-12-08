//
//  CLIEnvironment.swift
//  Easydict
//

import Foundation

// MARK: - CLIEnvironment

/// Shared environment and login-shell helpers for local CLI integrations.
enum CLIEnvironment {
    /// Merges colon-separated paths in order, dropping duplicate and empty entries.
    static func mergePathEntries(_ inherited: String?, _ loginShell: String?) -> String {
        var seen = Set<String>()
        var result: [String] = []
        for source in [inherited, loginShell] {
            guard let source else { continue }
            for entry in source.split(separator: ":") {
                let path = String(entry)
                if seen.insert(path).inserted {
                    result.append(path)
                }
            }
        }
        return result.joined(separator: ":")
    }

    /// Resolves which shell executable should run login-shell detection.
    ///
    /// Accepts the user's configured shell when it is an absolute executable path,
    /// and otherwise falls back to `/bin/zsh`.
    static func resolveLoginShellPath(environmentShell: String?) -> String {
        guard let environmentShell,
              environmentShell.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: environmentShell)
        else {
            return "/bin/zsh"
        }
        return environmentShell
    }

    /// Runs `which <name>` directly without a login shell.
    static func runWhich(_ name: String) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = [name]
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return path?.isEmpty == false ? path : nil
        } catch {
            return nil
        }
    }

    /// Returns the shell snippet that sources the runtime rc file for zsh or bash.
    static func loginShellRCSource(shellPath: String) -> String {
        switch URL(fileURLWithPath: shellPath).lastPathComponent {
        case "zsh":
            return #"if [ -r "$HOME/.zshrc" ]; then . "$HOME/.zshrc" >/dev/null 2>/dev/null; fi"#
        case "bash":
            return #"if [ -r "$HOME/.bashrc" ]; then . "$HOME/.bashrc" >/dev/null 2>/dev/null; fi"#
        default:
            return ""
        }
    }

    /// Runs a command via the user's login shell, returning trimmed stdout or `nil` on failure.
    ///
    /// Uses `-l` so the shell sources the user's profile and picks up their full PATH.
    /// Redirects stderr to `/dev/null` and drains stdout concurrently to avoid 64 KB pipe deadlocks.
    static func runViaLoginShell(_ command: String, shellPath: String? = nil) -> String? {
        let shell = shellPath ?? resolveLoginShellPath(
            environmentShell: ProcessInfo.processInfo.environment["SHELL"]
        )
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", command]
        process.standardOutput = pipe
        let devNullHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/null"))
        process.standardError = devNullHandle ?? Pipe()
        do {
            try process.run()
            var outputData = Data()
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outputData = pipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            process.waitUntilExit()
            try? devNullHandle?.close()
            readGroup.wait()
            guard process.terminationStatus == 0 else { return nil }
            let path = String(data: outputData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return path?.isEmpty == false ? path : nil
        } catch {
            try? devNullHandle?.close()
            return nil
        }
    }
}
