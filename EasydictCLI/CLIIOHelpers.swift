//
//  CLIIOHelpers.swift
//  EasydictCLI
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import ArgumentParser
import Darwin
import Foundation

// MARK: - Client Runner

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
