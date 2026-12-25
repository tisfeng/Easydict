//
//  EasydictCLI.swift
//  EasydictCLI
//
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
    @Flag(name: .long, help: "Read input text from the macOS clipboard.") var clipboard = false

    @Flag(name: .long, help: "Read input text from the currently selected text in the frontmost app.")
    var selected = false
}

// MARK: - EasydictCLI

@main
struct EasydictCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "easydict",
        abstract: "Native command-line interface for Easydict.",
        discussion: """
        EXAMPLES:
          easydict translate "Hello, world!" --to zh-Hans
          easydict t "hello" -s deepl
          easydict t "hello" -s deepl -s google
          easydict t --clipboard --all
          echo "Bonjour" | easydict translate --to en --copy
          easydict polish "This sentence need better grammar."
          easydict ocr screenshot.png --translate --to zh-Hans
          easydict speak "Hello, world!" --lang en
          easydict query "ephemeral" --window mini
          easydict services --enabled
          easydict history --limit 10
          easydict favorites add "serendipity"

        Run 'easydict help <subcommand>' or 'easydict <subcommand> -h' for full options.
        """,
        version: AppTargetResolution.resolve().formattedVersion,
        subcommands: [
            TranslateCommand.self,
            PolishCommand.self,
            OCRCommand.self,
            DetectCommand.self,
            SelectedTextCommand.self,
            SpeakCommand.self,
            QueryCommand.self,
            ActionCommand.self,
            ServicesCommand.self,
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
          easydict translate "Hello, world!" --to zh-Hans
          easydict t "hello" -s deepl
          easydict t "hello" -s deepl -s openai
          easydict t "hello" --all --window mini
          easydict t --clipboard --copy
          easydict t "serendipity" -s apple --type dictionary --anki
          echo "Bonjour" | easydict t --from fr --to en --json
        """,
        aliases: ["t"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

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

    @Flag(name: .long, help: "Record the translation into the vocabulary notebook.") var record = false

    @Flag(name: .long, help: "Add the translation result to Anki via AnkiConnect (single-service mode).")
    var anki = false

    @Flag(name: .long, help: "Copy the translated text to the macOS clipboard.") var copy = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    @Flag(name: .long, help: "Output newline-delimited JSON events for streaming.") var jsonl = false

    func run() throws {
        if all, !service.isEmpty {
            throw ValidationError("Do not combine --all with --service.")
        }

        let isBatch = all || service.count > 1
        if isBatch, anki {
            throw ValidationError("--anki is only supported in single-service mode.")
        }

        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let shouldStream = !isBatch && stream && (!json || jsonl)

        let payload = CLITranslatePayload(
            text: inputText,
            sourceLanguage: from,
            targetLanguage: to,
            serviceType: service.count == 1 ? service[0] : nil,
            serviceTypes: service.isEmpty ? nil : service,
            allEnabledServices: all ? true : nil,
            window: window,
            appleDictionaryNames: dict.isEmpty ? nil : dict,
            queryMode: type,
            stream: shouldStream,
            recordVocabulary: record,
            addToAnki: anki ? true : nil
        )

        var streamedAnyChunk = false
        let response = try runClient {
            try client.send(CLIRequest(cmd: .translate, translate: payload)) { chunk in
                streamedAnyChunk = true
                if jsonl {
                    CLIOutput.writeJSONLine(CLIResponseFrame.chunk(chunk))
                } else {
                    CLIOutput.writeStdout(chunk)
                }
            }
        }

        if let batch = response.translateBatch {
            let formatted = formatBatchOutput(batch)
            if copy {
                CLIOutput.copyToClipboard(formatted)
            }
            if jsonl {
                CLIOutput.writeJSONLine(response)
            } else if json {
                CLIOutput.writePrettyJSON(batch)
            } else {
                CLIOutput.writeStdoutLine(formatted)
            }
            return
        }

        guard let result = response.translate else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if copy {
            CLIOutput.copyToClipboard(result.translatedText)
        }

        if jsonl {
            CLIOutput.writeJSONLine(response)
        } else if json {
            CLIOutput.writePrettyJSON(result)
        } else if streamedAnyChunk {
            if !result.translatedText.hasSuffix("\n") {
                CLIOutput.writeStdout("\n")
            }
        } else {
            CLIOutput.writeStdoutLine(result.translatedText)
        }

        if let ankiResult = result.ankiResult, !json, !jsonl {
            let prefix = ankiResult.ok ? "Anki" : "Anki error"
            if let message = ankiResult.message, !message.isEmpty {
                CLIOutput.writeStderrLine("\(prefix): \(message)")
            }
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
    static let configuration = CommandConfiguration(
        commandName: "polish",
        abstract: "Polish text silently using Easydict's Polishing service or another AI service.",
        discussion: """
        EXAMPLES:
          easydict polish "This sentence need better grammar."
          easydict p --clipboard --copy
          echo "We was working on this." | easydict polish --json
        """,
        aliases: ["p"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @Argument(help: "Text to polish. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(
        name: [.short, .long],
        help: "Polishing or custom-prompt AI service ID/name (defaults to Polishing)."
    ) var service: String?

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Flag(inversion: .prefixedNo, help: "Stream output incrementally.") var stream = true

    @Flag(name: .long, help: "Copy the polished text to the macOS clipboard.") var copy = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    @Flag(name: .long, help: "Output newline-delimited JSON events for streaming.") var jsonl = false

    func run() throws {
        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let shouldStream = stream && (!json || jsonl)

        let payload = CLIPolishPayload(
            text: inputText,
            sourceLanguage: from,
            serviceType: service,
            stream: shouldStream
        )

        var streamedAnyChunk = false
        let response = try runClient {
            try client.send(CLIRequest(cmd: .polish, polish: payload)) { chunk in
                streamedAnyChunk = true
                if jsonl {
                    CLIOutput.writeJSONLine(CLIResponseFrame.chunk(chunk))
                } else {
                    CLIOutput.writeStdout(chunk)
                }
            }
        }

        guard let result = response.polish else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if copy {
            CLIOutput.copyToClipboard(result.polishedText)
        }

        if jsonl {
            CLIOutput.writeJSONLine(response)
        } else if json {
            CLIOutput.writePrettyJSON(result)
        } else if streamedAnyChunk {
            if !result.polishedText.hasSuffix("\n") {
                CLIOutput.writeStdout("\n")
            }
        } else {
            CLIOutput.writeStdoutLine(result.polishedText)
        }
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
          easydict ocr example.png
          easydict ocr --clipboard --copy
          easydict ocr --screenshot --translate --to zh-Hans
          easydict ocr formula.png --engine openai --json
        """
    )

    @OptionGroup var global: GlobalOptions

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

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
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

        if json {
            CLIOutput.writePrettyJSON(result)
        } else {
            CLIOutput.writeStdoutLine(primaryText)
        }
    }

    // MARK: Private

    private func buildPayload() throws -> CLIOCRPayload {
        let activeSources = [clipboard, screenshot, imagePath != nil].filter { $0 }.count
        if activeSources > 1 {
            throw ValidationError("Specify only one image source: <image-path>, --clipboard, or --screenshot.")
        }

        let shouldTranslate: Bool? = translate ? true : nil

        if clipboard {
            return CLIOCRPayload(
                source: .clipboard,
                sourceLanguage: from,
                engine: engine,
                translate: shouldTranslate,
                targetLanguage: to,
                serviceType: service
            )
        }
        if screenshot {
            return CLIOCRPayload(
                source: .screenshot,
                sourceLanguage: from,
                engine: engine,
                translate: shouldTranslate,
                targetLanguage: to,
                serviceType: service
            )
        }

        if let imagePath {
            if imagePath == "-" {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                guard !data.isEmpty else {
                    throw ValidationError("No image data received from stdin.")
                }
                return CLIOCRPayload(
                    source: .data,
                    imageDataBase64: data.base64EncodedString(),
                    sourceLanguage: from,
                    engine: engine,
                    translate: shouldTranslate,
                    targetLanguage: to,
                    serviceType: service
                )
            }
            let absolutePath = URL(fileURLWithPath: imagePath).standardizedFileURL.path
            return CLIOCRPayload(
                source: .file,
                imagePath: absolutePath,
                sourceLanguage: from,
                engine: engine,
                translate: shouldTranslate,
                targetLanguage: to,
                serviceType: service
            )
        }

        if isatty(STDIN_FILENO) == 0 {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty else {
                throw ValidationError("No image data received from stdin.")
            }
            return CLIOCRPayload(
                source: .data,
                imageDataBase64: data.base64EncodedString(),
                sourceLanguage: from,
                engine: engine,
                translate: shouldTranslate,
                targetLanguage: to,
                serviceType: service
            )
        }

        throw ValidationError("Provide an image path, '-', --clipboard, or --screenshot.")
    }
}

// MARK: - DetectCommand

struct DetectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "detect",
        abstract: "Detect the language of text.",
        discussion: """
        EXAMPLES:
          easydict detect "Bonjour tout le monde"
          easydict detect --clipboard --json
          echo "こんにちは" | easydict detect
        """
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @Argument(help: "Text to detect. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let response = try runClient {
            try client.send(CLIRequest(cmd: .detect, detect: CLIDetectPayload(text: inputText)))
        }

        guard let result = response.detect else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if json {
            CLIOutput.writePrettyJSON(result)
        } else {
            CLIOutput.writeStdoutLine(result.sourceLanguage)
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
          easydict selected-text
          easydict selected-text --json
        """
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .selectedText))
        }

        guard let result = response.selectedText else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if json {
            CLIOutput.writePrettyJSON(result)
        } else if let text = result.selectedText {
            CLIOutput.writeStdoutLine(text)
        }
    }
}

// MARK: - SpeakCommand

struct SpeakCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "speak",
        abstract: "Speak text aloud using Easydict's text-to-speech (TTS) engine.",
        discussion: """
        EXAMPLES:
          easydict speak "Hello, world!"
          easydict speak "ephemeral" --lang en -s youdao --accent us
          easydict tts --clipboard --no-wait
        """,
        aliases: ["tts"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @Argument(help: "Text to speak. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(name: [.short, .long], help: "Language BCP-47 code (default: auto-detected).") var lang: String?

    @Option(name: [.short, .long], help: "TTS service ID (e.g. apple, youdao, google, bing, baidu).")
    var service: String?

    @Option(name: .long, help: "Optional pronunciation accent (for example: us, uk).") var accent: String?

    @Flag(name: .long, help: "Return immediately without waiting for playback to finish.") var noWait = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let payload = CLISpeakPayload(
            text: inputText,
            language: lang,
            serviceType: service,
            accent: accent,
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
          easydict query "hello"
          easydict q "bonjour" --from fr --to en --window mini
          easydict q --clipboard
          easydict q --image screenshot.png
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
        let client = global.makeClient()
        let resolvedText: String?
        if image != nil {
            resolvedText = nil
        } else if source.clipboard || source.selected || !text.isEmpty || isatty(STDIN_FILENO) == 0 {
            resolvedText = try CLIInput.resolveText(arguments: text, source: source, client: client)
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

// MARK: - CLIQueryMode + ExpressibleByArgument

extension CLIQueryMode: ExpressibleByArgument {}

// MARK: - CLIWindowTarget + ExpressibleByArgument

extension CLIWindowTarget: ExpressibleByArgument {}

func runClient<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as UDSClientError {
        CLIOutput.writeStderrLine("easydict: \(error.localizedDescription)")
        throw ExitCode(error.exitCode.rawValue)
    } catch let error as ExitCode {
        throw error
    } catch {
        CLIOutput.writeStderrLine("easydict: \(error.localizedDescription)")
        throw ExitCode(CLIExitCode.generalError.rawValue)
    }
}

// MARK: - CLIInput

enum CLIInput {
    // MARK: Internal

    static func resolveText(
        arguments: [String],
        source: TextSourceOptions,
        client: UDSClient
    ) throws
        -> String {
        let activeSources = [source.clipboard, source.selected, !arguments.isEmpty].filter { $0 }.count
        if activeSources > 1 {
            throw ValidationError("Specify only one text source: <text>, --clipboard, or --selected.")
        }

        if source.clipboard {
            let text = try readClipboard()
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ValidationError("Clipboard does not contain text.")
            }
            return trimmed
        }

        if source.selected {
            let response = try runClient {
                try client.send(CLIRequest(cmd: .selectedText))
            }
            let selected = response.selectedText?.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !selected.isEmpty else {
                throw ValidationError("No text is currently selected.")
            }
            return selected
        }

        if arguments == ["-"] || (arguments.isEmpty && isatty(STDIN_FILENO) == 0) {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else {
                throw ValidationError("Stdin is not valid UTF-8 text.")
            }
            let trimmed = text.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else {
                throw ValidationError("Input text from stdin is empty.")
            }
            return trimmed
        }

        let joined = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw ValidationError("Provide input text as an argument, --clipboard, --selected, or pipe via stdin.")
        }
        return joined
    }

    // MARK: Private

    private static func readClipboard() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pbpaste")
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - CLIOutput

enum CLIOutput {
    static func writeStdout(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    static func writeStdoutLine(_ text: String) {
        writeStdout(text + "\n")
    }

    static func writeStderrLine(_ text: String) {
        if let data = (text + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    static func copyToClipboard(_ text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        process.standardInput = pipe
        do {
            try process.run()
            if let data = text.data(using: .utf8) {
                pipe.fileHandleForWriting.write(data)
            }
            pipe.fileHandleForWriting.closeFile()
            process.waitUntilExit()
        } catch {
            writeStderrLine("easydict: Failed to copy to clipboard: \(error.localizedDescription)")
        }
    }

    static func writePrettyJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            writeStdoutLine(text)
        }
    }

    static func writeJSONLine<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            writeStdoutLine(text)
        }
    }
}
