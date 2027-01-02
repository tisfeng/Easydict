//
//  LogArchiveExporterTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/09.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - LogArchiveExporterTests

@Suite("Log Archive Exporter", .tags(.utilities, .unit))
struct LogArchiveExporterTests {
    // MARK: Internal

    @MainActor
    @Test("Exports only the CLI effort tier stored under the service's own key")
    func exportsCLIEffort() throws {
        for type in [ServiceType.codexCLI, .claudeCode, .gitHubCopilot, .antigravityCLI] {
            let id = UUID().uuidString
            let metadata = try #require(QueryServiceFactory.shared.metadata(withTypeId: "\(type.rawValue)#\(id)"))
            let legacy = serviceConfigurationKey(.reasoningEffort, serviceType: type, id: id, defaultValue: "")
            let shared = serviceConfigurationKey(.cliEffort, serviceType: type, id: id, defaultValue: "")
            defer { Defaults.reset(legacy, shared) }

            Defaults[legacy] = "high"
            Defaults[shared] = "low"
            #expect(DiagnosticSettings.Services.Options(metadata).effort == (type == .codexCLI ? "high" : "low"))

            Defaults[legacy] = "unknown"
            Defaults[shared] = "unknown"
            #expect(DiagnosticSettings.Services.Options(metadata).effort == nil)
        }
    }

    @MainActor
    @Test("Exports the Custom OpenAI effort stored under the instance's own key")
    func exportsCustomOpenAIEffort() throws {
        let type = ServiceType.customOpenAI
        let id = UUID().uuidString
        let metadata = try #require(QueryServiceFactory.shared.metadata(withTypeId: "\(type.rawValue)#\(id)"))
        let legacy = serviceConfigurationKey(
            .reasoningEffort,
            serviceType: type,
            id: id,
            defaultValue: ReasoningEffort.off
        )
        let current = serviceConfigurationKey(
            .openAIReasoningEffort,
            serviceType: type,
            id: id,
            defaultValue: OpenAIReasoningEffort.default
        )
        defer { Defaults.reset(legacy, current) }

        Defaults[legacy] = .high
        #expect(DiagnosticSettings.Services.Options(metadata).effort == "default")

        Defaults[current] = .max
        #expect(DiagnosticSettings.Services.Options(metadata).effort == "max")
    }

    @Test("Builds dot-separated archive base name", .tags(.utilities, .unit))
    func testBuildsDotSeparatedArchiveBaseName() throws {
        let exporter = LogArchiveExporter()
        let date = try makeUTCDate("2026-11-23T10:36:27.839Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))

        #expect(
            exporter.archiveBaseName(appName: "Easydict", date: date, timeZone: utc)
                == "Easydict.log.2026-11-23.10-36-27-839"
        )
        #expect(
            exporter.archiveBaseName(appName: "Easydict Debug", date: date, timeZone: utc)
                == "Easydict.Debug.log.2026-11-23.10-36-27-839"
        )
        #expect(
            exporter.archiveBaseName(appName: "   ", date: date, timeZone: utc)
                == "Easydict.log.2026-11-23.10-36-27-839"
        )
    }

    @MainActor
    @Test("Exports organized logs and all shortcut bindings without raw credentials", .tags(.utilities, .unit))
    func testWrapsSingleChildDirectoryUnderMatchingRootFolder() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let settings = DiagnosticSettings()
        try writeFile(sandbox.source.appendingPathComponent("settings.json"), contents: Data("stale".utf8))
        let defaultLog = sandbox.source.appendingPathComponent("app/Default/com.izual.Easydict.log", isDirectory: false)
        let crashLog = sandbox.source.appendingPathComponent("app/Crash/Crash.log", isDirectory: false)
        let imageFile = sandbox.source.appendingPathComponent("app/Image/snip_image.png", isDirectory: false)
        try writeFile(defaultLog, contents: Data("default-log".utf8))
        try writeFile(crashLog, contents: Data("crash-log".utf8))
        try writeFile(imageFile, contents: Data([0x89, 0x50, 0x4E, 0x47]))

        let exporter = LogArchiveExporter()
        let date = try makeUTCDate("2026-11-23T10:36:27.839Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))

        let zipURL = try #require(
            exporter.exportDirectory(
                sandbox.source,
                to: sandbox.destination,
                appName: "Easydict",
                date: date,
                timeZone: utc,
                settings: settings
            )
        )
        let expectedBaseName = "Easydict.log.2026-11-23.10-36-27-839"
        #expect(zipURL.lastPathComponent == "\(expectedBaseName).zip")

        let entries = try listZipEntries(at: zipURL)
        #expect(!entries.isEmpty)
        let settingsPath = "\(expectedBaseName)/settings.json"
        #expect(entries.filter { $0 == settingsPath }.count == 1)
        #expect(entries.allSatisfy {
            $0 == "\(expectedBaseName)/" || $0 == settingsPath || $0.hasPrefix("\(expectedBaseName)/app/")
        })
        #expect(!entries.contains { $0.hasPrefix("app/") })

        try unzip(zipURL, to: sandbox.extracted)
        let extractedSettingsURL = sandbox.extracted.appendingPathComponent(settingsPath)
        let permissions = try FileManager.default
            .attributesOfItem(atPath: extractedSettingsURL.path)[.posixPermissions] as? Int
        #expect(permissions == 0o644)
        let data = try Data(contentsOf: extractedSettingsURL)
        let snapshot = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let usage = try #require(snapshot["usage"] as? [String: Any])
        #expect(Set(usage.keys) == ["version", "encrypted"])
        #expect(usage["version"] as? Int == 1)
        let encrypted = try #require(usage["encrypted"] as? String)
        let ciphertext = try #require(Data(base64Encoded: encrypted))
        #expect(!ciphertext.isEmpty)
        #expect(data.range(of: Data("queriesSinceTracking".utf8)) == nil)
        let shortcuts = try #require(snapshot["shortcuts"] as? [String: [String: Any]])
        let global = try #require(shortcuts["global"])
        let application = try #require(shortcuts["application"])
        #expect(Set(global.keys) == Set(ShortcutAction.globalActions.map(\.rawValue)))
        #expect(Set(application.keys) == Set(ShortcutAction.appActions.map(\.rawValue)))
        #expect((Array(global.values) + application.values).allSatisfy { $0 is String || $0 is NSNull })

        let providers = try #require(snapshot["providers"] as? [String: Any])
        #expect(providers["credentialsConfigured"] is [String: Bool])
        #expect(providers["deepLAuth"] == nil)
        #expect(snapshot["environment"] is [String: Any])
        #expect(snapshot["services"] is [String: Any])
        let topLevelItems = try FileManager.default.contentsOfDirectory(atPath: sandbox.extracted.path)
        #expect(topLevelItems == [expectedBaseName])

        let extractedRoot = sandbox.extracted.appendingPathComponent(expectedBaseName, isDirectory: true)
        #expect(
            try Data(contentsOf: extractedRoot.appendingPathComponent("app/Default/com.izual.Easydict.log"))
                == Data("default-log".utf8)
        )
        #expect(
            try Data(contentsOf: extractedRoot.appendingPathComponent("app/Crash/Crash.log"))
                == Data("crash-log".utf8)
        )
        #expect(
            try Data(contentsOf: extractedRoot.appendingPathComponent("app/Image/snip_image.png"))
                == Data([0x89, 0x50, 0x4E, 0x47])
        )
    }

    @Test("Preserves empty source and empty subdirectories under root folder", .tags(.utilities, .unit))
    func testPreservesEmptySourceAndSubdirectories() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let exporter = LogArchiveExporter()
        let date = try makeUTCDate("2026-11-23T10:36:27.839Z")
        let utc = try #require(TimeZone(secondsFromGMT: 0))

        let emptyZipURL = try #require(
            exporter.exportDirectory(
                sandbox.source,
                to: sandbox.destination,
                appName: "Easydict",
                date: date,
                timeZone: utc
            )
        )
        let expectedBaseName = "Easydict.log.2026-11-23.10-36-27-839"
        let emptyExtractDir = sandbox.extracted.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyExtractDir, withIntermediateDirectories: true)
        try unzip(emptyZipURL, to: emptyExtractDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: emptyExtractDir.path) == [expectedBaseName])

        let emptySubdir = sandbox.source.appendingPathComponent("app/EmptyDir", isDirectory: true)
        try FileManager.default.createDirectory(at: emptySubdir, withIntermediateDirectories: true)
        let nestedZipURL = try #require(
            exporter.exportDirectory(
                sandbox.source,
                to: sandbox.destination,
                appName: "Easydict",
                date: date.addingTimeInterval(1),
                timeZone: utc
            )
        )
        let nestedBaseName = "Easydict.log.2026-11-23.10-36-28-839"
        let nestedExtractDir = sandbox.extracted.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedExtractDir, withIntermediateDirectories: true)
        try unzip(nestedZipURL, to: nestedExtractDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: nestedExtractDir.path) == [nestedBaseName])

        var isDir: ObjCBool = false
        let extractedEmptySubdir = nestedExtractDir
            .appendingPathComponent("\(nestedBaseName)/app/EmptyDir", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: extractedEmptySubdir.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
    }

    @Test("Skips stale settings.json directory descendants and symbolic links", .tags(.utilities, .unit))
    func testSkipsStaleSettingsDirectoryAndSymlinks() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try writeFile(
            sandbox.source.appendingPathComponent("settings.json/nested.txt", isDirectory: false),
            contents: Data("stale-child".utf8)
        )
        let externalFile = sandbox.root.appendingPathComponent("secret.txt", isDirectory: false)
        try writeFile(externalFile, contents: Data("do-not-export".utf8))
        try FileManager.default.createSymbolicLink(
            at: sandbox.source.appendingPathComponent("escape.txt", isDirectory: false),
            withDestinationURL: externalFile
        )
        try writeFile(
            sandbox.source.appendingPathComponent("app/Default/app.log", isDirectory: false),
            contents: Data("ok".utf8)
        )

        let exporter = LogArchiveExporter()
        let zipURL = sandbox.destination.appendingPathComponent("logs.zip", isDirectory: false)
        let created = exporter.createZipArchive(
            at: zipURL,
            from: sandbox.source,
            rootFolderName: "Easydict.log.test",
            settings: Data("{}".utf8)
        )
        #expect(created)

        let entries = try listZipEntries(at: zipURL)
        #expect(entries.contains("Easydict.log.test/settings.json"))
        #expect(!entries.contains { $0.contains("nested.txt") })
        #expect(!entries.contains { $0.contains("escape.txt") })
    }

    // MARK: Private

    private struct Sandbox {
        let root: URL
        let source: URL
        let destination: URL
        let extracted: URL
    }

    private func makeSandbox() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EasydictLogArchiveTests-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("logs", isDirectory: true)
        let destination = root.appendingPathComponent("downloads", isDirectory: true)
        let extracted = root.appendingPathComponent("extracted", isDirectory: true)

        for directory in [source, destination, extracted] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return Sandbox(root: root, source: source, destination: destination, extracted: extracted)
    }

    private func cleanupSandbox(_ sandbox: Sandbox) {
        try? FileManager.default.removeItem(at: sandbox.root)
    }

    private func writeFile(_ fileURL: URL, contents: Data) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: fileURL)
    }

    private func makeUTCDate(_ iso8601String: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try #require(formatter.date(from: iso8601String))
    }

    private func listZipEntries(at zipURL: URL) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-Z1", zipURL.path]
        let stdout = Pipe()
        process.standardOutput = stdout
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let output = try #require(String(data: data, encoding: .utf8))
        return output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private func unzip(_ zipURL: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", zipURL.path, "-d", destination.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
