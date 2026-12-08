//
//  CLIInstallationStatusRow.swift
//  Easydict
//

import SFSafeSymbols
import SwiftUI

// MARK: - CLIInstallationStatusRow

/// Displays whether a local CLI binary is detectable on this machine along with a risk warning.
struct CLIInstallationStatusRow: View {
    // MARK: Lifecycle

    init(
        titleKey: LocalizedStringKey,
        riskWarningKey: LocalizedStringKey,
        notInstalledKey: LocalizedStringKey,
        detectPath: @escaping @Sendable () -> String?
    ) {
        self.titleKey = titleKey
        self.riskWarningKey = riskWarningKey
        self.notInstalledKey = notInstalledKey
        self.detectPath = detectPath
    }

    // MARK: Internal

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(titleKey)
                    .font(.body)
                if let path = detectedPath {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(riskWarningKey)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text(notInstalledKey)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if detectedPath != nil {
                Image(systemSymbol: .checkmarkCircleFill)
                    .foregroundStyle(.green)
            } else {
                Image(systemSymbol: .xmarkCircleFill)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { detect() }
    }

    // MARK: Private

    @State private var detectedPath: String?

    private let titleKey: LocalizedStringKey
    private let riskWarningKey: LocalizedStringKey
    private let notInstalledKey: LocalizedStringKey
    private let detectPath: @Sendable () -> String?

    private func detect() {
        let detectPath = detectPath
        Task.detached(priority: .utility) {
            let path = detectPath()
            await MainActor.run { detectedPath = path }
        }
    }
}

#if AGENT_CLI_DEBUG

// MARK: - CLIDebugLogSection

/// Settings section button that opens the floating debug log window for a CLI service.
struct CLIDebugLogSection: View {
    let buttonTitleKey: LocalizedStringKey
    let channel: CLIDebugChannel

    var body: some View {
        Section {
            Button(buttonTitleKey) {
                CLIDebugWindowController.toggle(for: channel)
            }
        }
    }
}
#endif
