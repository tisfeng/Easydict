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

// MARK: - EasydictCLI

@main
struct EasydictCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "easydict",
        abstract: "Native command-line interface for Easydict.",
        version: AppTargetResolution.resolve().formattedVersion,
        subcommands: [
            TranslateCommand.self,
            OCRCommand.self,
            DetectCommand.self,
            SelectedTextCommand.self,
            QueryCommand.self,
            ActionCommand.self,
            ServicesCommand.self,
            StatusCommand.self,
        ]
    )
}

// MARK: - TranslateCommand

struct TranslateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "translate",
        abstract: "Translate text silently using an Easydict translation service.",
        aliases: ["t"]
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Text to translate. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Option(name: [.short, .long], help: "Service type ID (for example: openai, deepl, google, apple).")
    var service: String?

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

    @Option(name: [.short, .long], help: "Target language BCP-47 code (auto-inferred when omitted).") var to: String?

    @Flag(inversion: .prefixedNo, help: "Stream output incrementally for streaming services.") var stream = true

    @Option(name: .long, help: "Query mode: auto, translate, dictionary, or sentence.") var type: CLIQueryMode = .auto

    @Option(name: .long, help: "Apple Dictionary names to query (can be repeated).") var dict: [String] = []

    @Flag(name: .long, help: "Record the translation into the vocabulary notebook.") var record = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    @Flag(name: .long, help: "Output newline-delimited JSON events for streaming.") var jsonl = false

    func run() throws {
        let inputText = try CLIInput.resolveText(arguments: text)
        let shouldStream = stream && (!json || jsonl)

        let payload = CLITranslatePayload(
            text: inputText,
            sourceLanguage: from,
            targetLanguage: to,
            serviceType: service,
            appleDictionaryNames: dict.isEmpty ? nil : dict,
            queryMode: type,
            stream: shouldStream,
            recordVocabulary: record
        )

        let client = global.makeClient()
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

        guard let result = response.translate else {
            throw ExitCode(CLIExitCode.generalError.rawValue)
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
    }
}

// MARK: - OCRCommand

struct OCRCommand: ParsableCommand {
    // MARK: Internal

    static let configuration = CommandConfiguration(
        commandName: "ocr",
        abstract: "Recognize text from an image file, stdin, clipboard, or interactive screenshot."
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Image file path, or '-' to read image bytes from stdin.") var imagePath: String?

    @Flag(name: .long, help: "Recognize text from the current clipboard image.") var clipboard = false

    @Flag(name: .long, help: "Trigger interactive screenshot capture and output recognized text.")
    var screenshot = false

    @Option(name: [.short, .long], help: "Source language BCP-47 code (default: auto).") var from: String?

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

        if json {
            CLIOutput.writePrettyJSON(result)
        } else {
            CLIOutput.writeStdoutLine(result.ocrText)
        }
    }

    // MARK: Private

    private func buildPayload() throws -> CLIOCRPayload {
        let activeSources = [clipboard, screenshot, imagePath != nil].filter { $0 }.count
        if activeSources > 1 {
            throw ValidationError("Specify only one image source: <image-path>, --clipboard, or --screenshot.")
        }

        if clipboard {
            return CLIOCRPayload(source: .clipboard, sourceLanguage: from)
        }
        if screenshot {
            return CLIOCRPayload(source: .screenshot, sourceLanguage: from)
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
                    sourceLanguage: from
                )
            }
            let absolutePath = URL(fileURLWithPath: imagePath).standardizedFileURL.path
            return CLIOCRPayload(source: .file, imagePath: absolutePath, sourceLanguage: from)
        }

        if isatty(STDIN_FILENO) == 0 {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty else {
                throw ValidationError("No image data received from stdin.")
            }
            return CLIOCRPayload(
                source: .data,
                imageDataBase64: data.base64EncodedString(),
                sourceLanguage: from
            )
        }

        throw ValidationError("Provide an image path, '-', --clipboard, or --screenshot.")
    }
}

// MARK: - DetectCommand

struct DetectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "detect",
        abstract: "Detect the language of text."
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Text to detect. Reads from stdin when omitted or '-'.") var text: [String] = []

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let inputText = try CLIInput.resolveText(arguments: text)
        let client = global.makeClient()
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
        abstract: "Read the currently selected text from the frontmost application."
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

// MARK: - QueryCommand

struct QueryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "query",
        abstract: "Open an Easydict query window with text or an image.",
        aliases: ["q"]
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Text to query. Reads from stdin if piped and omitted.") var text: [String] = []

    @Option(name: .long, help: "Image file path to open and OCR in the query window.") var image: String?

    @Option(name: .long, help: "Target window: fixed, mini, or main.") var window: CLIWindowTarget?

    @Flag(name: .long, help: "Fill the query window without starting translation automatically.")
    var noAutoQuery = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let resolvedText: String?
        if image != nil {
            resolvedText = nil
        } else if !text.isEmpty || isatty(STDIN_FILENO) == 0 {
            resolvedText = try? CLIInput.resolveText(arguments: text)
        } else {
            resolvedText = nil
        }

        let resolvedImagePath = image.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let payload = CLIQueryPayload(
            text: resolvedText,
            imagePath: resolvedImagePath,
            window: window,
            autoQuery: noAutoQuery ? false : nil
        )

        let client = global.makeClient()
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
        abstract: "Trigger an Easydict global shortcut action (for example: snip-translate, silent-screenshot-ocr)."
    )

    @OptionGroup var global: GlobalOptions

    @Argument(
        help: "Action name (input-translate, snip-translate, select-translate, pasteboard-translate, silent-screenshot-ocr, screenshot-ocr, pasteboard-ocr, show-mini-window, show-ocr-window, polish-and-replace, translate-and-replace, toggle-auto-select-text)."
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
        abstract: "List available Easydict translation and dictionary services."
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Only show services currently enabled in Easydict.") var enabled = false

    @Flag(name: .long, help: "Output structured JSON.") var json = false

    func run() throws {
        let client = global.makeClient()
        let response = try runClient {
            try client.send(CLIRequest(cmd: .services, services: CLIServicesPayload(enabledOnly: enabled)))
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
        abstract: "Show Easydict application and CLI socket status."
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

// MARK: - CLIQueryMode + ExpressibleByArgument

extension CLIQueryMode: ExpressibleByArgument {}

// MARK: - CLIWindowTarget + ExpressibleByArgument

extension CLIWindowTarget: ExpressibleByArgument {}

private func runClient<T>(_ body: () throws -> T) throws -> T {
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

private enum CLIInput {
    static func resolveText(arguments: [String]) throws -> String {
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
            throw ValidationError("Provide input text as an argument or pipe it via stdin.")
        }
        return joined
    }
}

// MARK: - CLIOutput

private enum CLIOutput {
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
