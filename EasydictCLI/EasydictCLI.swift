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
          edict t --clipboard --all
          echo "Bonjour" | edict t --to en --copy
          edict polish -i draft.md -o polished.md
          edict ocr screenshot.png --translate --to zh-Hans --format json -o ocr.json
          edict speak "Hello, world!" --lang en
          edict query "ephemeral" --window mini
          edict services --enabled
          edict history --limit 10
          edict favorites add "serendipity"

        Both 'easydict' and its short alias 'edict' invoke the same CLI.
        Run 'easydict help <subcommand>' or 'edict <subcommand> -h' for full options.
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

    @Flag(name: .long, help: "Record the translation into the vocabulary notebook.") var record = false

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

        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let shouldStream = !isBatch && stream && (resolvedFormat != .json)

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

        let streamWriter: CLIStreamFileWriter? = if let path = outputPath, shouldStream || resolvedFormat == .jsonl {
            CLIStreamFileWriter(path: path)
        } else {
            nil
        }
        defer { streamWriter?.close() }

        var streamedAnyChunk = false
        let response = try runClient {
            try client.send(CLIRequest(cmd: .translate, translate: payload)) { chunk in
                streamedAnyChunk = true
                if resolvedFormat == .jsonl {
                    if let streamWriter {
                        streamWriter.writeJSONLine(CLIResponseFrame.chunk(chunk))
                    } else {
                        CLIOutput.writeJSONLine(CLIResponseFrame.chunk(chunk))
                    }
                } else if let streamWriter {
                    streamWriter.writeText(chunk)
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
            switch resolvedFormat {
            case .jsonl:
                if let streamWriter {
                    streamWriter.writeJSONLine(response)
                } else {
                    CLIOutput.writeJSONLine(response)
                }
            case .json:
                try CLIOutput.writePrettyJSON(batch, to: outputPath)
            case .text:
                try CLIOutput.writeText(formatted, to: outputPath)
            }
            if streamWriter?.failed == true {
                throw ExitCode(CLIExitCode.generalError.rawValue)
            }
            return
        }

        guard let result = response.translate else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if copy {
            CLIOutput.copyToClipboard(result.translatedText)
        }

        switch resolvedFormat {
        case .jsonl:
            if let streamWriter {
                streamWriter.writeJSONLine(response)
            } else {
                CLIOutput.writeJSONLine(response)
            }
        case .json:
            try CLIOutput.writePrettyJSON(result, to: outputPath)
        case .text:
            if streamedAnyChunk {
                if !result.translatedText.hasSuffix("\n") {
                    if let streamWriter {
                        streamWriter.writeText("\n")
                    } else {
                        CLIOutput.writeStdout("\n")
                    }
                }
            } else {
                try CLIOutput.writeText(result.translatedText, to: outputPath)
            }
        }

        if streamWriter?.failed == true {
            throw ExitCode(CLIExitCode.generalError.rawValue)
        }

        if let ankiResult = result.ankiResult, resolvedFormat == .text {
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
          edict polish "This sentence need better grammar."
          edict p -i draft.md -o polished.md
          edict p --clipboard --copy
          echo "We was working on this." | edict polish --format json -o polished.json
        """,
        aliases: ["p"]
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var source: TextSourceOptions

    @OptionGroup var output: StreamOutputOptions

    @Argument(help: "Text to polish. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(
        name: [.short, .long],
        help: "Polishing or custom-prompt AI service ID/name (defaults to Polishing)."
    ) var service: String?

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Flag(inversion: .prefixedNo, help: "Stream output incrementally.") var stream = true

    @Flag(name: .long, help: "Copy the polished text to the macOS clipboard.") var copy = false

    func run() throws {
        let resolvedFormat = try output.resolveFormat()
        let outputPath = try output.output.map(CLIOutput.validateOutputPath)

        let client = global.makeClient()
        let inputText = try CLIInput.resolveText(arguments: text, source: source, client: client)
        let shouldStream = stream && (resolvedFormat != .json)

        let payload = CLIPolishPayload(
            text: inputText,
            sourceLanguage: from,
            serviceType: service,
            stream: shouldStream
        )

        let streamWriter: CLIStreamFileWriter? = if let path = outputPath, shouldStream || resolvedFormat == .jsonl {
            CLIStreamFileWriter(path: path)
        } else {
            nil
        }
        defer { streamWriter?.close() }

        var streamedAnyChunk = false
        let response = try runClient {
            try client.send(CLIRequest(cmd: .polish, polish: payload)) { chunk in
                streamedAnyChunk = true
                if resolvedFormat == .jsonl {
                    if let streamWriter {
                        streamWriter.writeJSONLine(CLIResponseFrame.chunk(chunk))
                    } else {
                        CLIOutput.writeJSONLine(CLIResponseFrame.chunk(chunk))
                    }
                } else if let streamWriter {
                    streamWriter.writeText(chunk)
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

        switch resolvedFormat {
        case .jsonl:
            if let streamWriter {
                streamWriter.writeJSONLine(response)
            } else {
                CLIOutput.writeJSONLine(response)
            }
        case .json:
            try CLIOutput.writePrettyJSON(result, to: outputPath)
        case .text:
            if streamedAnyChunk {
                if !result.polishedText.hasSuffix("\n") {
                    if let streamWriter {
                        streamWriter.writeText("\n")
                    } else {
                        CLIOutput.writeStdout("\n")
                    }
                }
            } else {
                try CLIOutput.writeText(result.polishedText, to: outputPath)
            }
        }
        if streamWriter?.failed == true {
            throw ExitCode(CLIExitCode.generalError.rawValue)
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
        let activeSources = [source.input != nil, source.clipboard, source.selected, !arguments.isEmpty]
            .filter { $0 }.count
        if activeSources > 1 {
            throw ValidationError("Specify only one text source: <text>, --input, --clipboard, or --selected.")
        }

        if let inputPath = source.input {
            return try readTextFile(at: inputPath)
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
            throw ValidationError("Provide input text as an argument, --input, --clipboard, --selected, or stdin.")
        }
        return joined
    }

    // MARK: Private

    private static func readTextFile(at path: String) throws -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ValidationError("Input file not found: \(path)")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ValidationError("Failed to read input file '\(path)': \(error.localizedDescription)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ValidationError("Input file is not valid UTF-8 text: \(path)")
        }
        let trimmed = text.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else {
            throw ValidationError("Input file is empty: \(path)")
        }
        return trimmed
    }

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
    // MARK: Internal

    @discardableResult
    static func validateOutputPath(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError("Output path cannot be empty.")
        }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        var targetIsDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &targetIsDir), targetIsDir.boolValue {
            throw ValidationError("Output path is a directory: \(url.path)")
        }
        let parentDir = url.deletingLastPathComponent().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir, isDirectory: &isDir), isDir.boolValue else {
            throw ValidationError("Output directory does not exist: \(parentDir)")
        }
        return url.path
    }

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

    static func writeText(_ text: String, to outputPath: String?) throws {
        guard let outputPath else {
            if !text.isEmpty {
                writeStdoutLine(text)
            }
            return
        }
        let content = text.isEmpty ? "" : (text.hasSuffix("\n") ? text : text + "\n")
        try writeFile(content, to: outputPath)
    }

    static func writePrettyJSON<T: Encodable>(_ value: T, to outputPath: String? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        guard let text = String(data: data, encoding: .utf8) else { return }
        if let outputPath {
            try writeFile(text + "\n", to: outputPath)
        } else {
            writeStdoutLine(text)
        }
    }

    static func writePrettyJSON<T: Encodable>(_ value: T) {
        try? writePrettyJSON(value, to: nil)
    }

    static func writeJSONLine<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(value),
           let text = String(data: data, encoding: .utf8) {
            writeStdoutLine(text)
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

    // MARK: Private

    private static func writeFile(_ text: String, to path: String) throws {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard let data = text.data(using: .utf8) else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw ValidationError("Failed to write output file '\(path)': \(error.localizedDescription)")
        }
    }
}

// MARK: - CLIStreamFileWriter

/// Lazily opens and streams UTF-8 text or NDJSON lines incrementally to a file.
/// Opening on the first write avoids clobbering existing files when a request fails before output starts.
final class CLIStreamFileWriter {
    // MARK: Lifecycle

    init(path: String) {
        self.url = URL(fileURLWithPath: path).standardizedFileURL
    }

    deinit {
        close()
    }

    // MARK: Internal

    private(set) var failed = false

    func writeText(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        writeData(data)
    }

    func writeJSONLine<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        if var data = try? encoder.encode(value) {
            data.append(UInt8(ascii: "\n"))
            writeData(data)
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    // MARK: Private

    private let url: URL
    private var handle: FileHandle?

    private func writeData(_ data: Data) {
        guard !failed else { return }
        if handle == nil {
            guard FileManager.default.createFile(atPath: url.path, contents: Data()),
                  let opened = try? FileHandle(forWritingTo: url)
            else {
                failed = true
                CLIOutput.writeStderrLine("easydict: Failed to open output file: \(url.path)")
                return
            }
            handle = opened
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            failed = true
            CLIOutput.writeStderrLine("easydict: Failed to write output file: \(error.localizedDescription)")
        }
    }
}
