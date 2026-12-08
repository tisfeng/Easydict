//
//  CLIDebugWindowController.swift
//  Easydict
//

#if AGENT_CLI_DEBUG
import AppKit
import Combine
import Foundation
import SwiftUI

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
