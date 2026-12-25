//
//  CLIRecordsAndAnkiCommands.swift
//  EasydictCLI
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import ArgumentParser
import Foundation

// MARK: - ActionCommand

struct ActionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "action",
        abstract: "Trigger an Easydict global shortcut action (for example: snip-translate, silent-screenshot-ocr).",
        discussion: """
        SUPPORTED ACTIONS:
          input-translate, snip-translate, select-translate, pasteboard-translate,
          silent-screenshot-ocr, screenshot-ocr, pasteboard-ocr, show-mini-window,
          show-ocr-window, polish-and-replace, translate-and-replace, toggle-auto-select-text

        EXAMPLES:
          easydict action snip-translate
          easydict action silent-screenshot-ocr
          easydict action show-mini-window
        """
    )

    @OptionGroup var global: GlobalOptions

    @Argument(
        help: ArgumentHelp(
            "Action name (input-translate, snip-translate, select-translate, pasteboard-translate, "
                + "silent-screenshot-ocr, screenshot-ocr, pasteboard-ocr, show-mini-window, "
                + "show-ocr-window, polish-and-replace, translate-and-replace, toggle-auto-select-text)."
        )
    ) var name: String

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .action, action: CLIActionPayload(name: name)))
        }

        if json, let result = response.action {
            CLIOutput.writePrettyJSON(result)
        }
    }
}

// MARK: - ServicesCommand

struct ServicesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "services",
        abstract: "List available Easydict translation and dictionary services.",
        discussion: """
        EXAMPLES:
          easydict services
          easydict services --enabled
          easydict services --enabled --window mini
          easydict services --json
        """
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Only show services currently enabled in the target window.") var enabled = false

    @Option(name: .long, help: "Window profile to inspect: fixed (default), mini, or main.")
    var window: CLIWindowTarget?

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let response = try runClient {
            try client.send(
                CLIRequest(
                    cmd: .services,
                    services: CLIServicesPayload(enabledOnly: enabled, window: window)
                )
            )
        }

        guard let services = response.services else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if json {
            CLIOutput.writePrettyJSON(services)
            return
        }

        for item in services {
            let state = item.enabled ? "enabled" : "disabled"
            let streamTag = item.isStream ? "stream" : "sync"
            CLIOutput.writeStdoutLine("\(item.id)\t\(state)\t\(streamTag)\t\(item.name)")
        }
    }
}

// MARK: - StatusCommand

struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show Easydict application and CLI socket status.",
        discussion: """
        EXAMPLES:
          easydict status
          easydict status --json
        """
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .status))
        }

        guard let status = response.status else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if json {
            CLIOutput.writePrettyJSON(status)
            return
        }

        CLIOutput.writeStdoutLine("App: \(status.bundleIdentifier) \(status.version) (\(status.build))")
        CLIOutput.writeStdoutLine("Socket: \(status.socketPath)")
        let httpState = status.httpServerEnabled ? "enabled (port \(status.httpPort))" : "disabled"
        CLIOutput.writeStdoutLine("HTTP Server: \(httpState)")
    }
}

// MARK: - HistoryCommand

struct HistoryCommand: ParsableCommand {
    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List query history records.")

        @OptionGroup var global: GlobalOptions

        @Option(name: [.short, .long], help: "Filter records by substring match.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to return.") var limit: Int?

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            try RecordsRunner.list(
                category: .history,
                search: search,
                limit: limit,
                json: json,
                client: global.makeClient()
            )
        }
    }

    struct Export: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Export query history as CSV or JSON.")

        @OptionGroup var global: GlobalOptions

        @Option(name: [.short, .long], help: "Filter records before exporting.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to export.") var limit: Int?

        @Flag(name: .long, help: "Export as JSON instead of CSV.") var json = false

        func run() throws {
            try RecordsRunner.export(
                category: .history,
                search: search,
                limit: limit,
                json: json,
                client: global.makeClient()
            )
        }
    }

    struct Clear: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Clear all query history records.")

        @OptionGroup var global: GlobalOptions

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            try RecordsRunner.clear(category: .history, json: json, client: global.makeClient())
        }
    }

    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "Inspect, search, export, or clear Easydict query history.",
        discussion: """
        EXAMPLES:
          easydict history
          easydict history --search "hello" --limit 20
          easydict history export > history.csv
          easydict history clear
        """,
        subcommands: [
            List.self,
            Export.self,
            Clear.self,
        ],
        defaultSubcommand: List.self
    )
}

// MARK: - FavoritesCommand

struct FavoritesCommand: ParsableCommand {
    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List favorite records.")

        @OptionGroup var global: GlobalOptions

        @Option(name: [.short, .long], help: "Filter records by substring match.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to return.") var limit: Int?

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            try RecordsRunner.list(
                category: .favorites,
                search: search,
                limit: limit,
                json: json,
                client: global.makeClient()
            )
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add an entry to favorites.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Text to save to favorites.") var text: [String]

        @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

        @Option(name: [.short, .long], help: "Target language BCP-47 code (default: auto).") var to: String?

        @Option(name: .long, help: "Optional translated result to store with the favorite.") var translation: String?

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            let joined = text.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else {
                throw ValidationError("Provide text to add to favorites.")
            }
            let payload = CLIRecordsPayload(
                category: .favorites,
                operation: .add,
                text: joined,
                fromLanguage: from,
                toLanguage: to,
                translatedResult: translation
            )
            let response = try runClient {
                try global.makeClient().send(CLIRequest(cmd: .records, records: payload))
            }
            guard let result = response.records else {
                throw ExitCode(CLIExitCode.generalError.rawValue)
            }
            if json {
                CLIOutput.writePrettyJSON(result)
            } else if let message = result.action?.message {
                CLIOutput.writeStdoutLine(message)
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove a favorite by text or record UUID.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Exact query text to remove.") var text: [String] = []

        @Option(name: .long, help: "Record UUID to remove.") var id: String?

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            let joined = text.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard id != nil || !joined.isEmpty else {
                throw ValidationError("Provide query text or --id to remove.")
            }
            let payload = CLIRecordsPayload(
                category: .favorites,
                operation: .remove,
                text: joined.isEmpty ? nil : joined,
                id: id
            )
            let response = try runClient {
                try global.makeClient().send(CLIRequest(cmd: .records, records: payload))
            }
            guard let result = response.records else {
                throw ExitCode(CLIExitCode.generalError.rawValue)
            }
            if json {
                CLIOutput.writePrettyJSON(result)
            } else if let message = result.action?.message {
                CLIOutput.writeStdoutLine(message)
            }
        }
    }

    struct Export: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Export favorites as CSV or JSON.")

        @OptionGroup var global: GlobalOptions

        @Option(name: [.short, .long], help: "Filter records before exporting.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to export.") var limit: Int?

        @Flag(name: .long, help: "Export as JSON instead of CSV.") var json = false

        func run() throws {
            try RecordsRunner.export(
                category: .favorites,
                search: search,
                limit: limit,
                json: json,
                client: global.makeClient()
            )
        }
    }

    struct Clear: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Clear all favorite records.")

        @OptionGroup var global: GlobalOptions

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            try RecordsRunner.clear(category: .favorites, json: json, client: global.makeClient())
        }
    }

    static let configuration = CommandConfiguration(
        commandName: "favorites",
        abstract: "Manage Easydict favorite words and translations.",
        discussion: """
        EXAMPLES:
          easydict favorites
          easydict fav --search "serendipity"
          easydict fav add "serendipity" --from en --to zh-Hans --translation "意外发现"
          easydict fav remove "serendipity"
          easydict fav export > favorites.csv
        """,
        subcommands: [
            List.self,
            Add.self,
            Remove.self,
            Export.self,
            Clear.self,
        ],
        defaultSubcommand: List.self,
        aliases: ["fav"]
    )
}

// MARK: - AnkiCommand

struct AnkiCommand: ParsableCommand {
    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "add",
            abstract: "Translate or look up text and add a note to Anki."
        )

        @OptionGroup var global: GlobalOptions

        @OptionGroup var source: TextSourceOptions

        @Argument(help: "Text to look up and add to Anki. Reads from stdin when omitted or '-'.")
        var text: [String] = []

        @Option(name: [.short, .long], help: "Service ID or display name (defaults to primary enabled service).")
        var service: String?

        @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

        @Option(name: [.short, .long], help: "Target language BCP-47 code (auto-inferred when omitted).")
        var to: String?

        @Flag(name: .long, help: "Output structured JSON.") var json = false

        func run() throws {
            let client = global.makeClient()
            let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
            let payload = CLIAnkiPayload(
                text: inputText,
                sourceLanguage: from,
                targetLanguage: to,
                serviceType: service
            )
            let response = try runClient {
                try client.send(CLIRequest(cmd: .anki, anki: payload))
            }
            guard let result = response.anki else {
                throw ExitCode(CLIExitCode.generalError.rawValue)
            }
            if json {
                CLIOutput.writePrettyJSON(result)
            } else {
                CLIOutput.writeStdoutLine(result.message)
            }
        }
    }

    static let configuration = CommandConfiguration(
        commandName: "anki",
        abstract: "Send Easydict lookup results to Anki via AnkiConnect.",
        discussion: """
        EXAMPLES:
          easydict anki add "ephemeral"
          easydict anki add "ephemeral" -s apple --json
          easydict anki add --clipboard
        """,
        subcommands: [Add.self],
        defaultSubcommand: Add.self
    )
}

// MARK: - RecordsRunner

private enum RecordsRunner {
    static func list(
        category: CLIRecordCategory,
        search: String?,
        limit: Int?,
        json: Bool,
        client: UDSClient
    ) throws {
        let payload = CLIRecordsPayload(
            category: category,
            operation: .list,
            search: search,
            limit: limit
        )
        let response = try runClient {
            try client.send(CLIRequest(cmd: .records, records: payload))
        }
        guard let result = response.records else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        if json {
            CLIOutput.writePrettyJSON(result.records ?? [])
            return
        }
        for item in result.records ?? [] {
            let translation = (item.translatedResult ?? "").replacingOccurrences(of: "\n", with: " ")
            CLIOutput.writeStdoutLine("\(item.timestamp)\t\(item.queryText)\t\(translation)")
        }
    }

    static func export(
        category: CLIRecordCategory,
        search: String?,
        limit: Int?,
        json: Bool,
        client: UDSClient
    ) throws {
        if json {
            try list(category: category, search: search, limit: limit, json: true, client: client)
            return
        }
        let payload = CLIRecordsPayload(
            category: category,
            operation: .exportCSV,
            search: search,
            limit: limit
        )
        let response = try runClient {
            try client.send(CLIRequest(cmd: .records, records: payload))
        }
        guard let csv = response.records?.csv else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        CLIOutput.writeStdoutLine(csv)
    }

    static func clear(category: CLIRecordCategory, json: Bool, client: UDSClient) throws {
        let payload = CLIRecordsPayload(category: category, operation: .clear)
        let response = try runClient {
            try client.send(CLIRequest(cmd: .records, records: payload))
        }
        guard let result = response.records else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        if json {
            CLIOutput.writePrettyJSON(result)
        } else if let message = result.action?.message {
            CLIOutput.writeStdoutLine(message)
        }
    }
}
