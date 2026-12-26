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
        guard !path.isEmpty else {
            throw ValidationError("Output path cannot be empty.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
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

// MARK: - CLIStreamOutput

/// Open the destination only on the first chunk. Complete, non-streamed results use atomic writes.
final class CLIStreamOutput {
    // MARK: Lifecycle

    init(format: CLIOutputFormat, path: String?) {
        self.format = format
        self.path = path
    }

    deinit {
        try? file?.close()
    }

    // MARK: Internal

    func writeChunk(_ chunk: String) throws {
        guard !chunk.isEmpty, format != .json else { return }
        try write(format == .jsonl ? jsonLine(.chunk(chunk)) + "\n" : chunk)
        streamed = true
    }

    func finish<T: Encodable>(_ frame: CLIResponseFrame, value: T, text: String, copy: Bool) throws {
        if copy { CLIOutput.copyToClipboard(text) }
        switch format {
        case .json:
            try CLIOutput.writePrettyJSON(value, to: path)
        case .jsonl:
            let line = try jsonLine(frame)
            if streamed {
                try write(line + "\n")
            } else {
                try CLIOutput.writeText(line, to: path)
            }
        case .text:
            if !streamed {
                try CLIOutput.writeText(text, to: path)
            } else if !text.hasSuffix("\n") {
                try write("\n")
            }
        }
        try file?.close()
        file = nil
    }

    // MARK: Private

    private let format: CLIOutputFormat
    private let path: String?
    private var file: FileHandle?
    private var streamed = false

    private func jsonLine(_ frame: CLIResponseFrame) throws -> String {
        let data = try JSONEncoder().encode(frame)
        guard let line = String(data: data, encoding: .utf8) else {
            throw ValidationError("JSON output is not valid UTF-8 text.")
        }
        return line
    }

    private func write(_ text: String) throws {
        guard let path else {
            CLIOutput.writeStdout(text)
            return
        }
        if file == nil {
            guard FileManager.default.createFile(atPath: path, contents: nil) else {
                throw ValidationError("Failed to open output file: \(path)")
            }
            file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        }
        try file?.write(contentsOf: Data(text.utf8))
    }
}
