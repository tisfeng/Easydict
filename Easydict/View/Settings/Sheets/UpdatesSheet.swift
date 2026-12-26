//
//  UpdatesSheet.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - UpdatesSheet

struct UpdatesSheet: View {
    // MARK: Internal

    let version: String

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("setting.general.startup_and_update.check_for_updates")
                        Text("setting.general.startup_and_update.latest_version \(displayedLatestVersion)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("setting.general.startup_and_update.check_now") {
                        AppUpdater.shared.updater.checkForUpdates()
                    }
                }

                Toggle(isOn: $checkUpdaterViewModel.autoChecksForUpdates) {
                    Text("setting.general.startup_and_update.auto_check")
                }

                Toggle(
                    isOn: $includeBetaUpdates.didSet(execute: { state in
                        AnalyticsService.logEvent(
                            withName: "settings",
                            parameters: ["include_beta_updates": state]
                        )
                        if state {
                            AppUpdater.shared.updater.checkForUpdates()
                        }
                    })
                ) {
                    SettingRowLabel(
                        titleKey: "setting.general.startup_and_update.include_beta",
                        subtitleKey: "setting.general.startup_and_update.include_beta.description"
                    )
                }
            }
        }
        .formStyle(.grouped)
        .task(id: includeBetaUpdates) {
            latestVersion = await GitHubReleaseFetcher.newerVersion(
                than: version,
                includePrerelease: includeBetaUpdates
            )
        }
    }

    // MARK: Private

    @StateObject private var checkUpdaterViewModel = CheckUpdaterViewModel()
    @State private var latestVersion: String?

    @Default(.includeBetaUpdates) private var includeBetaUpdates

    /// Never lower than the running version.
    private var displayedLatestVersion: String {
        guard let latestVersion else {
            return version
        }
        return latestVersion
    }
}

// MARK: - CheckUpdaterViewModel

private final class CheckUpdaterViewModel: ObservableObject {
    // MARK: Lifecycle

    init() {
        updater
            .publisher(for: \.automaticallyChecksForUpdates)
            .assign(to: &$autoChecksForUpdates)
    }

    // MARK: Internal

    @Published var autoChecksForUpdates = true {
        didSet {
            updater.automaticallyChecksForUpdates = autoChecksForUpdates
        }
    }

    // MARK: Private

    private let updater = AppUpdater.shared.updater
}

#Preview {
    UpdatesSheet(version: "2.30.0")
}
