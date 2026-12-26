//
//  LaunchArguments.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import ArgumentParser
import Foundation

/// The GUI also receives arguments from Launch Services, Xcode and the test host.
struct LaunchArguments: ParsableArguments {
    // MARK: Internal

    @Flag(name: [.customShort("h"), .long], help: "Show help.") var help = false

    @Option(name: [.customShort("q"), .customLong("queryText")], help: "Query text.") var queryText: [String] = []

    @Option(name: [.customShort("d"), .customLong("detectText")], help: "Detect the language of text.")
    var detectText: [String] = []

    static func parseForLaunch(_ arguments: [String]) throws -> Self {
        // AppKit and XCTest pass single-dash long options. ArgumentParser can interpret
        // their letters as a pack of short options (including -d, -q or -h).
        let input = arguments.prefix { $0 != "--" }
        let filtered = input.indices.compactMap { index -> String? in
            let argument = input[index]
            if ["-q", "-d", "--queryText", "--detectText"].contains(argument) {
                guard index + 1 < input.endIndex, !input[index + 1].hasPrefix("-") else { return nil }
            } else if argument.hasPrefix("-"), !argument.hasPrefix("--"), argument != "-h",
                      !argument.hasPrefix("-q="), !argument.hasPrefix("-d=") {
                return nil
            }
            return argument
        }
        return try parse(filtered)
    }

    /// A malformed option must never terminate the application.
    @MainActor
    static func handleLaunch() {
        do {
            let arguments = try parseForLaunch(Array(CommandLine.arguments.dropFirst()))
            if arguments.help {
                logInfo(helpMessage())
                return
            }
            let query = arguments.queryText.first
            let detection = arguments.detectText.first
            guard query != nil || detection != nil else { return }

            // Let the application delegate finish setting up windows and shortcuts.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                if let query {
                    QueryWindowManager.shared.showFloating(
                        .fixed,
                        queryText: query.trim(),
                        autoQuery: true,
                        actionType: .invokeQuery
                    )
                }
                if let detection {
                    QueryWindowManager.shared.background.detect(detection) { language in
                        logInfo(language)
                    }
                }
            }
        } catch {
            logInfo(message(for: error))
        }
    }

    // MARK: Private

    @Argument(parsing: .allUnrecognized, help: .hidden) private var systemArguments: [String] = []
}
