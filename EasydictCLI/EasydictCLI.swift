//
//  EasydictCLI.swift
//  EasydictCLI
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import ArgumentParser
import Darwin
import Foundation

// MARK: - GlobalOptions

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Do not automatically launch Easydict if it is not running.") var noLaunch = false

    @Option(name: .long, help: "Target Easydict bundle identifier (defaults to the enclosing app).")
    var bundleId: String?

    @Option(name: .long, help: "Override the Unix domain socket path.") var socket: String?

    func makeClient() -> UDSClient {
        let target = AppTargetResolution.resolve(
            bundleIDOverride: bundleId,
            socketOverride: socket
        )
        return UDSClient(target: target, autoLaunch: !noLaunch)
    }
}

// MARK: - TextSourceOptions

struct TextSourceOptions: ParsableArguments {
    @Option(name: [.short, .long], help: "Read input text from a UTF-8 text file.") var input: String?

    @Flag(name: .long, help: "Read input text from the macOS clipboard.") var clipboard = false

    @Flag(name: .long, help: "Read input text from the currently selected text in the frontmost app.")
    var selected = false

    var hasExplicitSource: Bool {
        input != nil || clipboard || selected
    }
}

// MARK: - CLIOutputFormat

enum CLIOutputFormat: String, CaseIterable, ExpressibleByArgument {
    case text
    case json
    case jsonl
}

// MARK: - CLIStandardOutputFormat

enum CLIStandardOutputFormat: String, CaseIterable, ExpressibleByArgument {
    case text
    case json
}

// MARK: - StreamOutputOptions

struct StreamOutputOptions: ParsableArguments {
    @Option(name: .long, help: "Output format: text (default), json, or jsonl.") var format: CLIOutputFormat?

    @Flag(name: .long, help: "Output structured JSON (shorthand for --format json).") var json = false

    @Flag(name: .long, help: "Output newline-delimited JSON events (shorthand for --format jsonl).") var jsonl = false

    @Option(name: [.short, .long], help: "Write output to a file path instead of stdout.") var output: String?

    func resolveFormat() throws -> CLIOutputFormat {
        if json, jsonl {
            throw ValidationError("Do not combine --json with --jsonl.")
        }
        if let format {
            if json, format != .json {
                throw ValidationError("Conflicting output format options: --format \(format.rawValue) and --json.")
            }
            if jsonl, format != .jsonl {
                throw ValidationError("Conflicting output format options: --format \(format.rawValue) and --jsonl.")
            }
            return format
        }
        if jsonl { return .jsonl }
        if json { return .json }
        return .text
    }
}

// MARK: - StandardOutputOptions

struct StandardOutputOptions: ParsableArguments {
    @Option(name: .long, help: "Output format: text (default) or json.") var format: CLIStandardOutputFormat?

    @Flag(name: .long, help: "Output structured JSON (shorthand for --format json).") var json = false

    @Option(name: [.short, .long], help: "Write output to a file path instead of stdout.") var output: String?

    func resolveFormat() throws -> CLIStandardOutputFormat {
        if let format {
            if json, format != .json {
                throw ValidationError("Conflicting output format options: --format \(format.rawValue) and --json.")
            }
            return format
        }
        return json ? .json : .text
    }
}

// MARK: - EasydictCLI

@main
struct EasydictCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "easydict",
        abstract: "Native command-line interface for Easydict (short alias: edict).",
        discussion: """
        EXAMPLES:
          edict translate "Hello, world!" --to zh-Hans
          edict t "hello" -s deepl -s google
          edict t -i article.txt --to zh-Hans -o article_zh.txt
          edict t -i article.txt -s deepl --format json -o result.json
          edict t "serendipity" --favorite --anki
          edict polish -i draft.md -o polished.md
          edict summary -i article.md -o summary.md
          edict explain "spill the tea"
          edict ocr screenshot.png --translate --to zh-Hans --format json -o ocr.json
          edict speak "Hello, world!" --lang en
          edict query "ephemeral" --window mini
          edict services --enabled
          edict languages --search chinese

        Both 'easydict' and its short alias 'edict' invoke the same CLI.
        Run 'easydict help <subcommand>' or 'edict <subcommand> -h' for full options.
        """,
        version: AppTargetResolution.resolve().formattedVersion,
        subcommands: [
            TranslateCommand.self,
            PolishCommand.self,
            SummaryCommand.self,
            ExplainCommand.self,
            OCRCommand.self,
            DetectCommand.self,
            SelectedTextCommand.self,
            SpeakCommand.self,
            QueryCommand.self,
            ActionCommand.self,
            ServicesCommand.self,
            LanguagesCommand.self,
            HistoryCommand.self,
            FavoritesCommand.self,
            AnkiCommand.self,
            StatusCommand.self,
        ]
    )
}

// MARK: - TranslateCommand

struct TranslateCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "translate",
        abstract: "Translate text silently using one or more Easydict services.",
        discussion: """
        EXAMPLES:
          edict translate "Hello, world!" --to zh-Hans
          edict t "hello" -s deepl
          edict t "hello" -s deepl -s openai
          edict t -i article.txt --to zh-Hans -o article_zh.txt
          edict t -i article.txt -s deepl --format json -o result.json
          edict t "hello" --all --window mini --format json -o compare.json
          edict t --clipboard --copy
          edict t "serendipity" -s apple --type dictionary --anki
        """,
        aliases: ["t"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @OptionGroup var output: StreamOutputOptions

    @Argument(help: "Text to translate. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(
        name: [.short, .long],
        help: "Service ID or display name (e.g. deepl, openai, google, apple, or 'Custom OpenAI 1'). Repeat to compare multiple services."
    ) var service: [String] = []

    @Flag(name: .long, help: "Translate concurrently with all services enabled in the target window.") var all = false

    @Option(name: .long, help: "Window profile for --all or default service selection: fixed, mini, or main.")
    var window: CLIWindowTarget?

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Option(name: [.short, .long], help: "Target language BCP-47 code (auto-inferred when omitted).") var to: String?

    @Flag(inversion: .prefixedNo, help: "Stream output incrementally for single-service streaming queries.")
    var stream = true

    @Option(name: .long, help: "Query mode: auto, translate, dictionary, or sentence.") var type: CLIQueryMode = .auto

    @Option(name: .long, help: "Apple Dictionary names to query (can be repeated).") var dict: [String] = []

    @Flag(
        name: .long,
        help: "Save the translation to words.jsonl. Enable Vocabulary Notebook in Settings → General → Integrations first."
    ) var record = false

    @Flag(
        name: [.customLong("favorite"), .customLong("fav")],
        help: "Save the translation to Easydict favorites (single-service mode)."
    ) var favorite = false

    @Flag(name: .long, help: "Add the translation result to Anki via AnkiConnect (single-service mode).")
    var anki = false

    @Flag(name: .long, help: "Copy the translated text to the macOS clipboard.") var copy = false

    func run() throws {
        if all, !service.isEmpty {
            throw ValidationError("Do not combine --all with --service.")
        }

        let isBatch = all || service.count > 1
        if isBatch, anki {
            throw ValidationError("--anki is only supported in single-service mode.")
        }
        if isBatch, favorite {
            throw ValidationError("--favorite is only supported in single-service mode.")
        }

        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let shouldStream = !isBatch && stream && (resolvedFormat != .json)

        let payload = CLITranslatePayload(
            text: inputText,
            sourceLanguage: from,
            targetLanguage: to,
            serviceTypes: service,
            allEnabledServices: all,
            window: window,
            appleDictionaryNames: dict.isEmpty ? nil : dict,
            queryMode: type,
            stream: shouldStream,
            recordVocabulary: record,
            addToFavorites: favorite,
            addToAnki: anki
        )

        let writer = CLIStreamOutput(format: resolvedFormat, path: outputPath)
        let response = try runClient {
            try client.send(CLIRequest(cmd: .translate, translate: payload), onChunk: writer.writeChunk)
        }

        if let batch = response.translateBatch {
            try writer.finish(response, value: batch, text: formatBatchOutput(batch), copy: copy)
            if batch.allSatisfy({ $0.error != nil }) {
                throw ExitCode(CLIExitCode.generalError.rawValue)
            }
            return
        }

        guard let result = response.translate else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        try writer.finish(response, value: result, text: result.translatedText, copy: copy)

        if resolvedFormat == .text {
            if let message = result.favoriteResult?.message {
                CLIOutput.writeStderrLine("Favorites: \(message)")
            }
            if let action = result.ankiResult, let message = action.message {
                CLIOutput.writeStderrLine("\(action.ok ? "Anki" : "Anki error"): \(message)")
            }
        }
        if anki, result.ankiResult?.ok != true {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
    }

    // MARK: Private

    private func formatBatchOutput(_ items: [CLITranslateItem]) -> String {
        items.map { item in
            let header = "[\(item.serviceName) (\(item.serviceType))]"
            if let error = item.error {
                return "\(header)\nError: \(error)"
            }
            return "\(header)\n\(item.translatedText ?? "")"
        }.joined(separator: "\n\n")
    }
}

// MARK: - PolishCommand

struct PolishCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "polish",
        abstract: "Polish text silently using Easydict's Polishing service or another AI service.",
        discussion: """
        EXAMPLES:
          edict polish "This sentence need better grammar."
          edict p -i draft.md -o polished.md
          edict p --clipboard --copy
          echo "We was working on this." | edict polish --format json -o polished.json
        """,
        aliases: ["p"]
    )

    func run() throws {
        try options.run(.polish)
    }

    // MARK: Private

    @OptionGroup private var options: AIToolOptions
}

// MARK: - SummaryCommand

struct SummaryCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "summary",
        abstract: "Summarize text silently using Easydict's Summary service or another AI service.",
        discussion: """
        EXAMPLES:
          edict summary -i article.md -o summary.md
          edict sum --clipboard --copy
          cat notes.txt | edict summary --format json -o summary.json
        """,
        aliases: ["sum"]
    )

    func run() throws {
        try options.run(.summary)
    }

    // MARK: Private

    @OptionGroup private var options: AIToolOptions
}

// MARK: - ExplainCommand

struct ExplainCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "explain",
        abstract: "Explain phrases, idioms, code, or errors using Easydict's Explain service.",
        discussion: """
        EXAMPLES:
          edict explain "spill the tea"
          edict exp -i error.log -o explanation.md
          edict exp --selected --copy
        """,
        aliases: ["exp"]
    )

    func run() throws {
        try options.run(.explain)
    }

    // MARK: Private

    @OptionGroup private var options: AIToolOptions
}

// MARK: - AIToolOptions

private struct AIToolOptions: ParsableArguments {
    @OptionGroup var global: GlobalOptions
    @OptionGroup var source: TextSourceOptions
    @OptionGroup var output: StreamOutputOptions

    @Argument(help: "Input text. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(name: [.short, .long], help: "Chat service ID or name. Defaults to the built-in tool.") var service: String?

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Flag(inversion: .prefixedNo, help: "Stream output incrementally.") var stream = true

    @Flag(name: .long, help: "Copy the result to the macOS clipboard.") var copy = false

    func run(_ command: CLICommand) throws {
        let format = try output.resolveFormat()
        let path = try output.output.map(CLIOutput.validateOutputPath)
        let writer = CLIStreamOutput(format: format, path: path)
        let client = global.makeClient()
        let payload = CLIAIToolPayload(
            text: try CLIInput.resolveText(arguments: text, source: source, client: client),
            sourceLanguage: from,
            serviceType: service,
            stream: stream && format != .json
        )
        let response = try runClient {
            try client.send(CLIRequest(cmd: command, aiTool: payload), onChunk: writer.writeChunk)
        }
        guard let result = response.aiTool else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }
        try writer.finish(response, value: result, text: result.text, copy: copy)
    }
}

// MARK: - OCRCommand

struct OCRCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "ocr",
        abstract: "Recognize text from an image file, stdin, clipboard, or interactive screenshot.",
        discussion: """
        EXAMPLES:
          edict ocr example.png
          edict ocr --clipboard --copy
          edict ocr --screenshot --translate --to zh-Hans -o translated.txt
          edict ocr formula.png --engine openai --format json -o formula.json
        """
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var output: StandardOutputOptions

    @Argument(help: "Image file path, or '-' to read image bytes from stdin.") var imagePath: String?

    @Flag(name: .long, help: "Recognize text from the current clipboard image.") var clipboard = false

    @Flag(name: .long, help: "Trigger interactive screenshot capture and output recognized text.")
    var screenshot = false

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Option(name: .long, help: "OCR engine ID or display name (e.g. apple, openai). Defaults to app OCR setting.")
    var engine: String?

    @Flag(name: .long, help: "Translate the recognized text immediately after OCR.") var translate = false

    @Option(name: [.short, .long], help: "Target language BCP-47 code when used with --translate.") var to: String?

    @Option(name: [.short, .long], help: "Translation service ID or display name when used with --translate.")
    var service: String?

    @Flag(name: .long, help: "Copy the recognized (or translated) text to the macOS clipboard.") var copy = false

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let payload = try buildPayload()
        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .ocr, ocr: payload))
        }

        guard let result = response.ocr else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        let primaryText = (translate ? result.translatedText : nil) ?? result.ocrText
        if copy {
            CLIOutput.copyToClipboard(primaryText)
        }

        switch resolvedFormat {
        case .json:
            try CLIOutput.writePrettyJSON(result, to: outputPath)
        case .text:
            try CLIOutput.writeText(primaryText, to: outputPath)
        }
    }

    // MARK: Private

    private func buildPayload() throws -> CLIOCRPayload {
        let activeSources = [clipboard, screenshot, imagePath != nil].filter { $0 }.count
        if activeSources > 1 {
            throw ValidationError("Specify only one image source: <image-path>, --clipboard, or --screenshot.")
        }

        let source: CLIOCRPayload.Source
        var path: String?
        var imageData: String?
        if clipboard {
            source = .clipboard
        } else if screenshot {
            source = .screenshot
        } else if let imagePath, imagePath != "-" {
            source = .file
            path = URL(fileURLWithPath: imagePath).standardizedFileURL.path
        } else if imagePath == "-" || isatty(STDIN_FILENO) == 0 {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty else {
                throw ValidationError("No image data received from stdin.")
            }
            source = .data
            imageData = data.base64EncodedString()
        } else {
            throw ValidationError("Provide an image path, '-', --clipboard, or --screenshot.")
        }

        return CLIOCRPayload(
            source: source,
            imagePath: path,
            imageDataBase64: imageData,
            sourceLanguage: from,
            engine: engine,
            translate: translate,
            targetLanguage: to,
            serviceType: service
        )
    }
}

// MARK: - CLIQueryMode + ExpressibleByArgument

extension CLIQueryMode: ExpressibleByArgument {}

// MARK: - CLIWindowTarget + ExpressibleByArgument

extension CLIWindowTarget: ExpressibleByArgument {}
