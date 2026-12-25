//
//  AppUpdater.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation
import Sparkle

final class AppUpdater {
    // MARK: Lifecycle

    private init() {
        self.updaterHelper = SPUUpdaterHelper()
        self.userDriverHelper = SPUUserDriverHelper()
        self.updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: updaterHelper,
            userDriverDelegate: userDriverHelper
        )
    }

    // MARK: Internal

    /// Sparkle Updater Helpers
    /// https://sparkle-project.org/documentation/publishing/#publishing-an-update

    class SPUUpdaterHelper: NSObject, SPUUpdaterDelegate {
        func allowedChannels(for updater: SPUUpdater) -> Set<String> {
            Defaults[.includeBetaUpdates] ? Set(["beta"]) : []
        }
    }

    class SPUUserDriverHelper: NSObject, SPUStandardUserDriverDelegate {
        var supportsGentleScheduledUpdateReminders: Bool {
            true
        }
    }

    static let shared = AppUpdater()

    var updater: SPUUpdater { updaterController.updater }

    // MARK: Private

    private let updaterController: SPUStandardUpdaterController

    private let updaterHelper: SPUUpdaterHelper
    private let userDriverHelper: SPUUserDriverHelper
}
