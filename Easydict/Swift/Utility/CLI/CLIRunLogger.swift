//
//  CLIRunLogger.swift
//  Easydict
//

import Defaults
import Foundation

// MARK: - CLIDebugChannel

/// Describes a CLI service's log directory and debug window configuration.
struct CLIDebugChannel: Sendable {
    let id: String
    let logDirectory: @Sendable () -> URL
    let windowTitle: @Sendable () -> String
    let clearTitle: @Sendable () -> String
    let showInFinderTitle: @Sendable () -> String
}

// MARK: - CLIDebugLogCenter

/// Broadcasts CLI debug log events via `NotificationCenter` without retaining runner instances.
final class CLIDebugLogCenter {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    static let shared = CLIDebugLogCenter()

    static let didAppendNotification = Notification.Name("CLIDebugLogDidAppend")
    static let channelIDKey = "channelID"
    static let textKey = "text"

    /// Posts a log snippet to observers for `channelID` (no-op when `AGENT_CLI_DEBUG` is disabled).
    func post(_ text: String, channelID: String) {
        #if AGENT_CLI_DEBUG
        NotificationCenter.default.post(
            name: Self.didAppendNotification,
            object: nil,
            userInfo: [
                Self.channelIDKey: channelID,
                Self.textKey: text,
            ]
        )
        #endif
    }
}

// MARK: - CLIRunLogger

/// Writes structured per-invocation CLI logs and forwards live output to `CLIDebugLogCenter`.
final class CLIRunLogger: @unchecked Sendable {
    // MARK: Lifecycle

    init(channel: CLIDebugChannel, command: String, prompt: String) {
        self.channel = channel
        self.saveLocally = Defaults[.localAutoSave]
        self.command = command
        self.prompt = prompt

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        self.timestamp = isoFormatter.string(from: Date())

        let fileFormatter = DateFormatter()
        fileFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dateString = fileFormatter.string(from: Date())
        let uuid = UUID().uuidString.lowercased()
        self.fileName = "\(dateString)_\(uuid).log"
    }

    // MARK: Internal

    /// Writes the request header once the subprocess starts.
    func start() {
        let header = """
        [REQUEST] \(timestamp)
        Command: \(command)
        Prompt: \(prompt)
        ---
        [STDOUT]
        """
        write(header + "\n")
        CLIDebugLogCenter.shared.post(header, channelID: channel.id)
    }

    /// Appends raw stdout text received during streaming.
    func appendStdout(_ text: String) {
        write(text)
        CLIDebugLogCenter.shared.post(text, channelID: channel.id)
    }

    /// Writes stderr and exit metadata once the subprocess terminates, then prunes old log files.
    func finish(stderr: String, exitCode: Int, duration: TimeInterval) {
        let footer = """

        [STDERR] \(stderr.isEmpty ? "(none)" : stderr)
        [EXIT] code=\(exitCode)  duration=\(String(format: "%.1f", duration))s
        """
        write(footer + "\n")
        CLIDebugLogCenter.shared.post(footer, channelID: channel.id)
        pruneOldLogs()
    }

    // MARK: Private

    private static let maxLogFiles = 50

    private let channel: CLIDebugChannel
    private let saveLocally: Bool
    private let command: String
    private let prompt: String
    private let timestamp: String
    private let fileName: String
    private let queue = DispatchQueue(label: "com.easydict.cli-run-logger", qos: .utility)

    private lazy var fileURL: URL? = {
        let pathManager = AppPathManager.current
        let logDir = channel.logDirectory()
        try? pathManager.ensureDirectoryExists(at: logDir)
        return logDir.appendingPathComponent(fileName)
    }()

    private func pruneOldLogs() {
        guard saveLocally, Defaults[.localAutoSave],
              let logDir = fileURL?.deletingLastPathComponent() else { return }
        queue.async {
            let fileManager = FileManager.default
            guard let urls = try? fileManager.contentsOfDirectory(
                at: logDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
            ) else { return }

            let logFiles = urls.filter { $0.pathExtension == "log" }
            guard logFiles.count > Self.maxLogFiles else { return }

            let sorted = logFiles.sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return lhsDate < rhsDate
            }

            let deleteCount = sorted.count - Self.maxLogFiles
            sorted.prefix(deleteCount).forEach { try? fileManager.removeItem(at: $0) }
        }
    }

    private func write(_ text: String) {
        guard saveLocally, Defaults[.localAutoSave], let url = fileURL else { return }
        queue.async {
            guard Defaults[.localAutoSave], let data = text.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: url.path) {
                if let handle = try? FileHandle(forWritingTo: url) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                }
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
