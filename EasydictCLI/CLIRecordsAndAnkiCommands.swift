//
//  CLIRecordsAndAnkiCommands.swift
//  EasydictCLI
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import ArgumentParser
import Darwin
import Foundation

// MARK: - DetectCommand

struct DetectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "detect",
        abstract: "Detect the language of text.",
        discussion: """
        EXAMPLES:
          edict detect "Bonjour tout le monde"
          edict detect -i document.txt --format json -o lang.json
          edict detect --clipboard --json
        """
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @OptionGroup var output: StandardOutputOptions

    @Argument(help: "Text to detect. Reads from stdin when omitted or '-'.") var text: [String] = []

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let response = try runClient {
            try client.send(CLIRequest(cmd: .detect, detect: CLIDetectPayload(text: inputText)))
        }

        guard let result = response.detect else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        switch resolvedFormat {
        case .json:
            try CLIOutput.writePrettyJSON(result, to: outputPath)
        case .text:
            try CLIOutput.writeText(result.sourceLanguage, to: outputPath)
        }
    }
}

// MARK: - SelectedTextCommand

struct SelectedTextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "selected-text",
        abstract: "Read the currently selected text from the frontmost application.",
        discussion: """
        EXAMPLES:
          edict selected-text
          edict selected-text --format json -o selected.json
        """
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var output: StandardOutputOptions

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .selectedText))
        }

        guard let result = response.selectedText else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        switch resolvedFormat {
        case .json:
            try CLIOutput.writePrettyJSON(result, to: outputPath)
        case .text:
            if let text = result.selectedText {
                try CLIOutput.writeText(text, to: outputPath)
            }
        }
    }
}

// MARK: - SpeakCommand

struct SpeakCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "speak",
        abstract: "Speak text aloud using Easydict's text-to-speech (TTS) engine.",
        discussion: """
        Without -s, use the app's speech preferences. Mili TTS (-s mili-tts) reads Mandarin,
        US English and mixed text offline. Language detection stays on your Mac.
        Apple speech handles unsupported languages and British English.

        EXAMPLES:
          edict speak "Hello, world!"
          edict speak "你好，Easydict" -s mili-tts --voice suqing --rate 0.8
          edict speak -i speech.txt --lang en
          edict speak "ephemeral" --lang en -s youdao --accent us
          edict tts --clipboard --no-wait
        """,
        aliases: ["tts"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @Argument(help: "Text to speak. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(name: [.short, .long], help: "Language BCP-47 code (default: auto-detected).") var lang: String?

    @Option(name: [.short, .long], help: "TTS service ID (mili-tts, apple, youdao, google, bing, baidu).")
    var service: String?

    @Option(name: .long, help: "Optional pronunciation accent (for example: us, uk).") var accent: String?

    @Option(name: .long, help: "Speech rate for this request (0.6–1.6, defaults to the app setting).") var rate: Double?

    @Option(name: .long, help: "Voice for this request with -s mili-tts: suqing, linxi, or luchuan.") var voice: String?

    @Flag(name: .long, help: "Return immediately without waiting for playback to finish.") var noWait = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func validate() throws {
        if let rate, !CLISpeakPayload.rateRange.contains(rate) {
            throw ValidationError("--rate must be between 0.6 and 1.6.")
        }
        if voice != nil, service?.lowercased() != CLISpeakPayload.miliService {
            throw ValidationError("--voice requires -s mili-tts.")
        }
    }

    func run() throws {
        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let payload = CLISpeakPayload(
            text: inputText,
            language: lang,
            serviceType: service,
            accent: accent,
            rate: rate,
            voice: voice,
            wait: !noWait
        )

        let response = try runClient {
            try client.send(CLIRequest(cmd: .speak, speak: payload))
        }

        if json, let result = response.action {
            CLIOutput.writePrettyJSON(result)
        }
    }
}

// MARK: - QueryCommand

struct QueryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "query",
        abstract: "Open an Easydict query window with text or an image.",
        discussion: """
        EXAMPLES:
          edict query "hello"
          edict q -i note.txt --to zh-Hans
          edict q "bonjour" --from fr --to en --window mini
          edict q --image screenshot.png
        """,
        aliases: ["q"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @Argument(help: "Text to query. Reads from stdin if piped and omitted.") var text: [String] = []

    @Option(name: .long, help: "Image file path to open and OCR in the query window.") var image: String?

    @Option(name: [.short, .long], help: "Source language BCP-47 code for the query window.") var from: String?

    @Option(name: [.short, .long], help: "Target language BCP-47 code for the query window.") var to: String?

    @Option(name: .long, help: "Target window: fixed, mini, or main.") var window: CLIWindowTarget?

    @Flag(name: .long, help: "Fill the query window without starting translation automatically.")
    var noAutoQuery = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        if image != nil, source.hasExplicitSource || !text.isEmpty {
            throw ValidationError("Do not combine --image with text input options.")
        }

        let client = global.makeClient()
        let resolvedText: String?
        if image != nil {
            resolvedText = nil
        } else if source.hasExplicitSource || !text.isEmpty {
            resolvedText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        } else if isatty(STDIN_FILENO) == 0 {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            if data.isEmpty {
                resolvedText = nil
            } else {
                guard let stdinText = String(data: data, encoding: .utf8) else {
                    throw ValidationError("Stdin is not valid UTF-8 text.")
                }
                let trimmed = stdinText.trimmingCharacters(in: .newlines)
                resolvedText = trimmed.isEmpty ? nil : trimmed
            }
        } else {
            resolvedText = nil
        }

        let resolvedImagePath = image.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let payload = CLIQueryPayload(
            text: resolvedText,
            imagePath: resolvedImagePath,
            window: window,
            autoQuery: noAutoQuery ? false : nil,
            sourceLanguage: from,
            targetLanguage: to
        )

        let response = try runClient {
            try client.send(CLIRequest(cmd: .query, query: payload))
        }

        if json, let result = response.action {
            CLIOutput.writePrettyJSON(result)
        }
    }
}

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
        abstract: "List available Easydict translation, dictionary, OCR, and TTS services.",
        discussion: """
        EXAMPLES:
          edict services
          edict services --enabled
          edict services --enabled --window mini
          edict services --ocr
          edict services --tts
          edict services --format json -o services.json
        """
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var output: StandardOutputOptions

    @Flag(name: .long, help: "Only show services currently enabled in the target window.") var enabled = false

    @Option(name: .long, help: "Window profile to inspect: fixed (default), mini, or main.")
    var window: CLIWindowTarget?

    @Flag(name: .long, help: "Only show services that support OCR (--engine).") var ocr = false

    @Flag(name: .long, help: "Only show services that support TTS (speak -s).") var tts = false

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let response = try runClient {
            try client.send(
                CLIRequest(
                    cmd: .services,
                    services: CLIServicesPayload(
                        enabledOnly: enabled,
                        window: window,
                        ocrOnly: ocr ? true : nil,
                        ttsOnly: tts ? true : nil
                    )
                )
            )
        }

        guard let services = response.services else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if resolvedFormat == .json {
            try CLIOutput.writePrettyJSON(services, to: outputPath)
            return
        }

        let lines = services.map { item in
            let state = item.enabled ? "enabled" : "disabled"
            let streamTag = item.isStream ? "stream" : "sync"
            var caps: [String] = []
            if item.supportsOCR == true { caps.append("ocr") }
            if item.supportsTTS == true { caps.append("tts") }
            let capText = caps.isEmpty ? "" : "\t[\(caps.joined(separator: ","))]"
            return "\(item.id)\t\(state)\t\(streamTag)\t\(item.name)\(capText)"
        }.joined(separator: "\n")
        try CLIOutput.writeText(lines, to: outputPath)
    }
}

// MARK: - LanguagesCommand

struct LanguagesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "languages",
        abstract: "List supported BCP-47 language codes and names.",
        discussion: """
        EXAMPLES:
          edict languages
          edict lang --search chinese
          edict languages --format json -o languages.json
        """,
        aliases: ["lang"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var output: StandardOutputOptions

    @Option(name: [.short, .long], help: "Filter languages by code or name substring.") var search: String?

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .languages))
        }

        guard var languages = response.languages else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if let query = search?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !query.isEmpty {
            languages = languages.filter { item in
                item.code.lowercased().contains(query)
                    || item.id.lowercased().contains(query)
                    || item.name.lowercased().contains(query)
                    || item.englishName.lowercased().contains(query)
            }
        }

        if resolvedFormat == .json {
            try CLIOutput.writePrettyJSON(languages, to: outputPath)
            return
        }

        let lines = languages.map { "\($0.code)\t\($0.name)\t\($0.englishName)" }.joined(separator: "\n")
        try CLIOutput.writeText(lines, to: outputPath)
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

    @OptionGroup var output: StandardOutputOptions

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .status))
        }

        guard let status = response.status else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if resolvedFormat == .json {
            try CLIOutput.writePrettyJSON(status, to: outputPath)
            return
        }

        let httpState = status.httpServerEnabled ? "enabled (port \(status.httpPort))" : "disabled"
        let text = [
            "App: \(status.bundleIdentifier) \(status.version) (\(status.build))",
            "Socket: \(status.socketPath)",
            "HTTP Server: \(httpState)",
        ].joined(separator: "\n")
        try CLIOutput.writeText(text, to: outputPath)
    }
}

// MARK: - HistoryCommand

struct HistoryCommand: ParsableCommand {
    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List query history records.")

        @OptionGroup var global: GlobalOptions

        @OptionGroup var output: StandardOutputOptions

        @Option(name: [.short, .long], help: "Filter records by substring match.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to return.") var limit: Int?

        func run() throws {
            let resolvedFormat = try output.resolveFormat()
            try RecordsRunner.list(
                RecordsQuery(
                    category: .history,
                    search: search,
                    limit: limit,
                    json: resolvedFormat == .json,
                    outputPath: output.output
                ),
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

        @Option(name: [.short, .long], help: "Write exported data to a file path instead of stdout.")
        var output: String?

        func run() throws {
            try RecordsRunner.export(
                RecordsQuery(
                    category: .history,
                    search: search,
                    limit: limit,
                    json: json,
                    outputPath: output
                ),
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

        @OptionGroup var output: StandardOutputOptions

        @Option(name: [.short, .long], help: "Filter records by substring match.") var search: String?

        @Option(name: [.short, .long], help: "Maximum number of records to return.") var limit: Int?

        func run() throws {
            let resolvedFormat = try output.resolveFormat()
            try RecordsRunner.list(
                RecordsQuery(
                    category: .favorites,
                    search: search,
                    limit: limit,
                    json: resolvedFormat == .json,
                    outputPath: output.output
                ),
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

        @Option(name: [.short, .long], help: "Write exported data to a file path instead of stdout.")
        var output: String?

        func run() throws {
            try RecordsRunner.export(
                RecordsQuery(
                    category: .favorites,
                    search: search,
                    limit: limit,
                    json: json,
                    outputPath: output
                ),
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

        @OptionGroup var output: StandardOutputOptions

        @Argument(help: "Text to look up and add to Anki. Reads from stdin when omitted or '-'.")
        var text: [String] = []

        @Option(name: [.short, .long], help: "Service ID or display name (defaults to primary enabled service).")
        var service: String?

        @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

        @Option(name: [.short, .long], help: "Target language BCP-47 code (auto-inferred when omitted).")
        var to: String?

        func run() throws {
            let resolvedFormat = try output.resolveFormat()
            let outputPath = try output.output.map(CLIOutput.validateOutputPath)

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
            if resolvedFormat == .json {
                try CLIOutput.writePrettyJSON(result, to: outputPath)
            } else {
                try CLIOutput.writeText(result.message, to: outputPath)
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

// MARK: - RecordsQuery

private struct RecordsQuery {
    let category: CLIRecordCategory
    let search: String?
    let limit: Int?
    let json: Bool
    let outputPath: String?
}

// MARK: - RecordsRunner

private enum RecordsRunner {
    static func list(_ query: RecordsQuery, client: UDSClient) throws {
        let outputPath = try query.outputPath.map(CLIOutput.validateOutputPath)
        let payload = CLIRecordsPayload(
            category: query.category,
            operation: .list,
            search: query.search,
            limit: query.limit
        )
        let response = try runClient {
            try client.send(CLIRequest(cmd: .records, records: payload))
        }
        guard let result = response.records else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        if query.json {
            try CLIOutput.writePrettyJSON(result.records ?? [], to: outputPath)
            return
        }
        let lines = (result.records ?? []).map { item in
            let translation = (item.translatedResult ?? "").replacingOccurrences(of: "\n", with: " ")
            return "\(item.timestamp)\t\(item.queryText)\t\(translation)"
        }.joined(separator: "\n")
        try CLIOutput.writeText(lines, to: outputPath)
    }

    static func export(_ query: RecordsQuery, client: UDSClient) throws {
        if query.json {
            try list(query, client: client)
            return
        }
        let outputPath = try query.outputPath.map(CLIOutput.validateOutputPath)
        let payload = CLIRecordsPayload(
            category: query.category,
            operation: .exportCSV,
            search: query.search,
            limit: query.limit
        )
        let response = try runClient {
            try client.send(CLIRequest(cmd: .records, records: payload))
        }
        guard let csv = response.records?.csv else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        try CLIOutput.writeText(csv, to: outputPath)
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
