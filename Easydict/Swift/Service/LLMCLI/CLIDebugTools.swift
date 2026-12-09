//
//  CLIDebugTools.swift
//  Easydict
//

import Defaults
import Foundation

#if AGENT_CLI_DEBUG
import AppKit
import Combine
import SwiftUI
#endif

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
        write(header)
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
        write(footer)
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

#if AGENT_CLI_DEBUG

// MARK: - CLIDebugWindowController

/// Manages floating debug log panels keyed by `CLIDebugChannel.id`.
///
/// Visible only in `AGENT_CLI_DEBUG` builds.
@MainActor
final class CLIDebugWindowController: NSWindowController {
    // MARK: Lifecycle

    private init(channel: CLIDebugChannel) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = channel.windowTitle()
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.center()
        panel.contentView = NSHostingView(rootView: CLIDebugView(channel: channel))
        super.init(window: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Internal

    /// Toggles the floating debug log window for `channel`.
    static func toggle(for channel: CLIDebugChannel) {
        let controller = controller(for: channel)
        controller.toggleVisibility()
    }

    // MARK: Private

    private static var controllers: [String: CLIDebugWindowController] = [:]

    private static func controller(for channel: CLIDebugChannel) -> CLIDebugWindowController {
        if let existing = controllers[channel.id] {
            return existing
        }
        let created = CLIDebugWindowController(channel: channel)
        controllers[channel.id] = created
        return created
    }

    private func toggleVisibility() {
        guard let window else { return }
        if window.isVisible {
            window.orderOut(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - CLIDebugViewModel

@MainActor
private final class CLIDebugViewModel: ObservableObject {
    // MARK: Lifecycle

    init(channel: CLIDebugChannel) {
        self.channel = channel
        let targetChannelID = channel.id
        NotificationCenter.default
            .publisher(for: CLIDebugLogCenter.didAppendNotification)
            .filter { ($0.userInfo?[CLIDebugLogCenter.channelIDKey] as? String) == targetChannelID }
            .compactMap { $0.userInfo?[CLIDebugLogCenter.textKey] as? String }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                self?.logText += text
            }
            .store(in: &cancellables)
    }

    // MARK: Internal

    @Published var logText = ""

    let channel: CLIDebugChannel

    func clear() {
        logText = ""
    }

    func showInFinder() {
        NSWorkspace.shared.open(channel.logDirectory())
    }

    // MARK: Private

    private var cancellables = Set<AnyCancellable>()
}

// MARK: - CLIDebugView

private struct CLIDebugView: View {
    // MARK: Lifecycle

    init(channel: CLIDebugChannel) {
        _viewModel = StateObject(wrappedValue: CLIDebugViewModel(channel: channel))
    }

    // MARK: Internal

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    viewModel.clear()
                } label: {
                    Text(verbatim: viewModel.channel.clearTitle())
                }
                Button {
                    viewModel.showInFinder()
                } label: {
                    Text(verbatim: viewModel.channel.showInFinderTitle())
                }
                Spacer()
            }
            .padding(8)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    Text(viewModel.logText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .id("bottom")
                }
                .onChange(of: viewModel.logText) { _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    // MARK: Private

    @StateObject private var viewModel: CLIDebugViewModel
}
#endif
