//
//  GitHubCopilotCatalogClient.swift
//  Easydict
//
//  Created by tisfeng on 2026/09/27.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - GitHubCopilotCatalogClient

/// Bounded single-use `Content-Length` JSON-RPC client for `copilot --server --stdio` `models.list`.
final class GitHubCopilotCatalogClient: @unchecked Sendable {
    // MARK: Internal

    static func fetchModelCatalog() async throws -> CLIModelCatalogSnapshot {
        let task = Task.detached(priority: .userInitiated) {
            guard let binary = GitHubCopilotACPClient.detectBinaryPath() else {
                throw GitHubCopilotError.notInstalled
            }
            let environment = GitHubCopilotACPClient.resolveEnvironment()
            let capabilities = try GitHubCopilotACPClient.capabilities(binary: binary, environment: environment)
            let sandbox = try GitHubCopilotACPClient.makeSandbox()
            defer { sandbox.remove() }
            try Task.checkCancellation()
            let home = sandbox.directories["home"] ?? sandbox.root
            let logs = sandbox.directories["logs"] ?? sandbox.root
            try GitHubCopilotACPClient.prepareAuthentication(in: home, environment: environment)

            var configuredDefault = GitHubCopilotACPClient.configuredDefaultModel(environment: environment)
            if configuredDefault == nil, capabilities.supportsACP {
                configuredDefault = try? await GitHubCopilotACPClient.shared.sessionDefault(
                    binaryPath: binary,
                    environment: environment,
                    isolationArguments: capabilities.isolationArguments
                )
                try Task.checkCancellation()
            }
            var processEnv = environment
            processEnv["COPILOT_HOME"] = home.path
            let arguments = ["--server", "--stdio", "--log-dir", logs.path] + capabilities
                .isolationArguments

            let client = GitHubCopilotCatalogClient()
            let rawModels = try await client.readModels(
                binary: binary,
                arguments: arguments,
                workingDirectory: sandbox.workingDirectory,
                environment: processEnv,
                defaultModelID: configuredDefault
            )
            return CLIModelCatalogSnapshot(models: rawModels, defaultModelID: configuredDefault, fetchedAt: Date())
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: Private

    private struct RawModel: Decodable {
        struct Capabilities: Decodable {
            struct Supports: Decodable {
                let reasoningEffort: Bool?
                let vision: Bool?
            }

            let supports: Supports?
        }

        struct Policy: Decodable {
            let state: String
        }

        let id: String
        let name: String?
        let capabilities: Capabilities?
        let policy: Policy?
        let supportedReasoningEfforts: [String]?

        var isAvailable: Bool { policy?.state != "disabled" }
    }

    private struct Reply: Decodable {
        struct Payload: Decodable {
            let ok: Bool?
            let protocolVersion: Int?
            let models: [RawModel]?
        }

        struct Failure: Decodable {
            let message: String
        }

        let id: Int?
        let result: Payload?
        let error: Failure?
    }

    private let lock = NSLock()
    private var cancelled = false
    private let maximumMessageSize = 4 * 1024 * 1024

    private static func convertModels(_ rawModels: [RawModel], defaultModelID: String?) -> [CLIModel] {
        var seen = Set<String>()
        let trimmedDefault = defaultModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return rawModels.compactMap { raw in
            guard !raw.id.isEmpty, raw.isAvailable, seen.insert(raw.id).inserted else { return nil }
            let efforts = (raw.id != "auto" && raw.capabilities?.supports?.reasoningEffort == true)
                ? CLIReasoningEffort.normalizedEfforts(raw.supportedReasoningEfforts ?? [])
                : []
            return CLIModel(
                id: raw.id,
                name: raw.name,
                supportedReasoningEfforts: efforts,
                isDefault: trimmedDefault != nil && raw.id == trimmedDefault,
                supportsImages: raw.capabilities?.supports?.vision ?? false
            )
        }
    }

    private func readModels(
        binary: String,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        defaultModelID: String?
    ) async throws
        -> [CLIModel] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try self.performReadModels(
                            binary: binary,
                            arguments: arguments,
                            workingDirectory: workingDirectory,
                            environment: environment,
                            defaultModelID: defaultModelID
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            lock.withLock { cancelled = true }
        }
    }

    private func performReadModels(
        binary: String,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        defaultModelID: String?
    ) throws
        -> [CLIModel] {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        if lock.withLock({ cancelled }) { throw CancellationError() }
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
        }

        try send(id: 1, method: "connect", to: input.fileHandleForWriting)
        var buffer = Data()
        var stderr = Data()
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        var descriptors = [
            pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: errors.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        var bytes = [UInt8](repeating: 0, count: 65_536)
        var connected = false

        while ProcessInfo.processInfo.systemUptime < deadline {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 100)
            if ready < 0 {
                if errno == EINTR { continue }
                throw GitHubCopilotError.catalogUnavailable
            }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let count = Darwin.read(descriptors[index].fd, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    descriptors[index].fd = -1
                    continue
                }
                if index == 1 {
                    stderr.append(contentsOf: bytes.prefix(count))
                    stderr = Data(stderr.suffix(65_536))
                    continue
                }
                buffer.append(contentsOf: bytes.prefix(count))
                guard buffer.count <= maximumMessageSize else { throw GitHubCopilotError.catalogUnavailable }
                while let message = try nextMessage(in: &buffer) {
                    let reply = try JSONDecoder().decode(Reply.self, from: message)
                    guard reply.id == 1 || reply.id == 2 else { continue }
                    if let error = reply.error {
                        throw GitHubCopilotACPClient.classifyError(message: error.message)
                    }
                    if reply.id == 1, !connected {
                        guard reply.result?.ok == true,
                              let version = reply.result?.protocolVersion,
                              (3 ... 4).contains(version) else {
                            throw GitHubCopilotError.catalogUnavailable
                        }
                        connected = true
                        try send(id: 2, method: "models.list", to: input.fileHandleForWriting)
                    } else if reply.id == 2, connected, let rawModels = reply.result?.models {
                        return Self.convertModels(rawModels, defaultModelID: defaultModelID)
                    }
                }
            }
            if descriptors[0].fd == -1 {
                throw GitHubCopilotACPClient.classifyError(
                    message: CLIEnvironment.cleanedStderr(String(data: stderr, encoding: .utf8) ?? "")
                )
            }
        }
        throw GitHubCopilotError.catalogUnavailable
    }

    private func send(id: Int, method: String, to handle: FileHandle) throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": [:],
        ])
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(body)
        try handle.write(contentsOf: frame)
    }

    private func nextMessage(in buffer: inout Data) throws -> Data? {
        guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let header = String(data: buffer[..<separator.lowerBound], encoding: .utf8) else {
            throw GitHubCopilotError.catalogUnavailable
        }
        let length = header.components(separatedBy: "\r\n").compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first
        guard let length, length > 0, length <= maximumMessageSize else {
            throw GitHubCopilotError.catalogUnavailable
        }
        let end = separator.upperBound + length
        guard buffer.count >= end else { return nil }
        let message = Data(buffer[separator.upperBound ..< end])
        buffer = Data(buffer[end...])
        return message
    }
}
