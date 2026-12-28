//
//  CrashReportArchiverTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/03.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CrashReportArchiverTests

@Suite("Crash Report Archiver", .tags(.utilities, .unit))
struct CrashReportArchiverTests {
    // MARK: Internal

    @Test("Archives matching IPS reports byte for byte regardless of bug type", .tags(.utilities, .unit))
    func testArchivesMatchingReportsWithoutChangingContents() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let matchingReports: [(source: String, archived: String, contents: Data)] = [
            (
                "Easydict-2026-12-03-224957.ips",
                "Easydict-2026-12-03_22.49.57.ips",
                makeIPSData(body: #"{"faultingThread":0,"termination":{"code":6}}"#)
            ),
            ("ExcUserFault_Easydict.ips", "ExcUserFault_Easydict.ips", makeIPSData(bugType: "288")),
        ]
        for report in matchingReports {
            try writeReport(report.source, in: sandbox.primarySource, data: report.contents)
        }
        try writeReport(
            "Easydict-debug.ips",
            in: sandbox.primarySource,
            data: makeIPSData(bundleID: "com.izual.Easydict-debug")
        )
        try writeReport("TextEdit.ips", in: sandbox.primarySource, data: makeIPSData(bundleID: "com.apple.TextEdit"))

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == matchingReports.count)
        #expect(archiver.archiveSystemCrashReports() == 0)
        let archivedFiles = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(archivedFiles == Set(matchingReports.map(\.archived)))
        for report in matchingReports {
            #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent(report.archived)) == report
                .contents)
            #expect(try Data(contentsOf: sandbox.primarySource.appendingPathComponent(report.source)) == report
                .contents)
        }
    }

    @Test("Deduplicates reports from primary and Retired directories", .tags(.utilities, .unit))
    func testDeduplicatesReportsAcrossSourceDirectories() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let primaryData = makeIPSData(body: #"{"source":"primary"}"#)
        let retiredData = makeIPSData(body: #"{"source":"retired"}"#)
        try writeReport("duplicate.ips", in: sandbox.primarySource, data: primaryData, modifiedAt: baseDate)
        try writeReport(
            "duplicate.ips", in: sandbox.retiredSource, data: retiredData, modifiedAt: baseDate.addingTimeInterval(60)
        )
        try writeReport("tie.ips", in: sandbox.primarySource, data: primaryData, modifiedAt: baseDate)
        try writeReport("tie.ips", in: sandbox.retiredSource, data: retiredData, modifiedAt: baseDate)
        try writeReport("retired-only.ips", in: sandbox.retiredSource)

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == 3)
        #expect(archiver.archiveSystemCrashReports() == 0)

        let archivedFiles = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(archivedFiles == ["duplicate.ips", "retired-only.ips", "tie.ips"])
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent("duplicate.ips")) == retiredData)
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent("tie.ips")) == primaryData)
    }

    @Test("Skips invalid reports and direct symlinks while archiving valid reports", .tags(.utilities, .unit))
    func testSkipsInvalidReportsAndDirectSymlinks() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try writeReport("ignored.diag", in: sandbox.primarySource)
        try writeReport("malformed.ips", in: sandbox.primarySource, data: Data("not json\n{}".utf8))
        try writeReport("empty.ips", in: sandbox.primarySource, data: Data())

        let outsideDirectory = sandbox.root.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try writeReport("outside.ips", in: outsideDirectory)
        try FileManager.default.createSymbolicLink(
            at: sandbox.primarySource.appendingPathComponent("symlink.ips"),
            withDestinationURL: outsideDirectory.appendingPathComponent("outside.ips")
        )

        let linkedSource = sandbox.root.appendingPathComponent("source-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedSource, withDestinationURL: outsideDirectory)

        // Scan the valid report after the directory containing the invalid files.
        let validData = makeIPSData(body: #"{"valid":true}"#)
        try writeReport("valid.ips", in: sandbox.retiredSource, data: validData)
        let archiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [sandbox.primarySource, linkedSource, sandbox.retiredSource]
        )

        #expect(archiver.archiveSystemCrashReports() == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path) == ["valid.ips"])
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent("valid.ips")) == validData)
    }

    @Test("Rejects symlinks in source and destination paths", .tags(.utilities, .unit))
    func testRejectsSymbolicLinksInSourceAndDestinationPaths() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let externalApp = sandbox.root.appendingPathComponent("external-app", isDirectory: true)
        let externalCrash = externalApp.appendingPathComponent("Crash", isDirectory: true)
        try FileManager.default.createDirectory(at: externalCrash, withIntermediateDirectories: true)
        let externalReports = [
            "external-1.ips": makeIPSData(body: #"{"id":1}"#),
            "external-2.ips": makeIPSData(body: #"{"id":2}"#),
        ]
        for (filename, data) in externalReports {
            try writeReport(filename, in: externalCrash, data: data)
        }

        let logs = sandbox.root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let appLink = logs.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: appLink, withDestinationURL: externalApp)
        let parentLinkArchiver = makeArchiver(
            sandbox: sandbox,
            destinationDirectory: appLink.appendingPathComponent("Crash", isDirectory: true),
            maxRetainedReports: 1
        )
        #expect(parentLinkArchiver.archiveSystemCrashReports() == 0)
        try writeReport("new.ips", in: sandbox.primarySource)
        #expect(parentLinkArchiver.archiveSystemCrashReports() == 0)

        let crashLink = sandbox.root.appendingPathComponent("crash-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: crashLink, withDestinationURL: externalCrash)
        let directLinkArchiver = makeArchiver(sandbox: sandbox, destinationDirectory: crashLink, maxRetainedReports: 1)
        #expect(directLinkArchiver.archiveSystemCrashReports() == 0)
        let externalFiles = try Set(FileManager.default.contentsOfDirectory(atPath: externalCrash.path))
        #expect(externalFiles == Set(externalReports.keys))
        for (filename, data) in externalReports {
            #expect(try Data(contentsOf: externalCrash.appendingPathComponent(filename)) == data)
        }

        try writeReport("retired.ips", in: sandbox.retiredSource)
        let diagnosticsLink = sandbox.root.appendingPathComponent("diagnostics-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: diagnosticsLink, withDestinationURL: sandbox.primarySource)
        let sourceLinkArchiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [diagnosticsLink.appendingPathComponent("Retired", isDirectory: true)]
        )
        #expect(sourceLinkArchiver.archiveSystemCrashReports() == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.destination.path))
    }

    @Test("Prunes oldest archived IPS reports while preserving legacy log files", .tags(.utilities, .unit))
    func testPrunesOldestIPSReportsAndPreservesLegacyLogs() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let legacyName = "Crash(Signal) 2026-01-01_00.00.00.log"
        let legacyData = Data("legacy crash log\nline 2\n".utf8)
        try writeReport("Crash(Signal) 2026-01-01 00:00:00.log", in: sandbox.destination, data: legacyData)

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        try writeReport("preexisting.ips", in: sandbox.destination, modifiedAt: baseDate.addingTimeInterval(-60))
        // Names sort in the opposite order from modification times.
        try writeReport("z-oldest.ips", in: sandbox.primarySource, modifiedAt: baseDate)
        try writeReport("b-newer.ips", in: sandbox.primarySource, modifiedAt: baseDate.addingTimeInterval(60))
        try writeReport("a-newest.ips", in: sandbox.primarySource, modifiedAt: baseDate.addingTimeInterval(120))

        let archiver = makeArchiver(sandbox: sandbox, maxRetainedReports: 2)
        #expect(archiver.archiveSystemCrashReports() == 2)
        #expect(archiver.archiveSystemCrashReports() == 0)
        let remainingFiles = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(remainingFiles == [legacyName, "a-newest.ips", "b-newer.ips"])
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent(legacyName)) == legacyData)
    }

    @Test("Skips older source reports when destination already holds newer reports", .tags(.utilities, .unit))
    func testDoesNotReCopyOlderSourceReportsWhenDestinationHasNewer() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        let newerData = makeIPSData(body: #"{"source":"archive"}"#)
        let oldName = "Easydict-2026-12-03-225001.ips"
        let archiveName = "Easydict-2026-12-03_22.50.01.ips"
        try writeReport(
            oldName,
            in: sandbox.destination,
            data: newerData,
            modifiedAt: baseDate.addingTimeInterval(60)
        )
        try writeReport(oldName, in: sandbox.primarySource, modifiedAt: baseDate.addingTimeInterval(120))
        try writeReport("source-older.ips", in: sandbox.primarySource, modifiedAt: baseDate)

        let archiver = makeArchiver(sandbox: sandbox, maxRetainedReports: 1)
        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path) == [archiveName])
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent(archiveName)) == newerData)
    }

    @Test("Replaces a zero-byte destination report", .tags(.utilities, .unit))
    func testReplacesZeroByteDestinationFile() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let filename = "Easydict-zero.ips"
        try writeReport(filename, in: sandbox.destination, data: Data())
        let sourceData = makeIPSData(body: #"{"ok":true}"#)
        try writeReport(filename, in: sandbox.primarySource, data: sourceData)

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == 1)
        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent(filename)) == sourceData)
    }

    // MARK: Private

    private struct Sandbox {
        let root: URL
        let primarySource: URL
        let retiredSource: URL
        let destination: URL
    }

    private func makeSandbox() throws -> Sandbox {
        let resolvedTemp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = resolvedTemp
            .appendingPathComponent("CrashReportArchiverTests-\(UUID().uuidString)", isDirectory: true)
        let primarySource = root.appendingPathComponent("DiagnosticReports", isDirectory: true)
        let retiredSource = primarySource.appendingPathComponent("Retired", isDirectory: true)
        let destination = root.appendingPathComponent("AppCrashLogs", isDirectory: true)

        try FileManager.default.createDirectory(at: retiredSource, withIntermediateDirectories: true)
        return Sandbox(
            root: root,
            primarySource: primarySource,
            retiredSource: retiredSource,
            destination: destination
        )
    }

    private func makeArchiver(
        sandbox: Sandbox,
        sourceDirectories: [URL]? = nil,
        destinationDirectory: URL? = nil,
        maxRetainedReports: Int = 30
    )
        -> CrashReportArchiver {
        CrashReportArchiver(
            sourceDirectories: sourceDirectories ?? [sandbox.primarySource, sandbox.retiredSource],
            trustedSourceRoot: sandbox.root,
            destinationDirectory: destinationDirectory ?? sandbox.destination,
            trustedDestinationRoot: sandbox.root,
            bundleIdentifier: "com.izual.Easydict",
            maxRetainedReports: maxRetainedReports
        )
    }

    private func cleanupSandbox(_ sandbox: Sandbox) {
        try? FileManager.default.removeItem(at: sandbox.root)
    }

    private func writeReport(
        _ filename: String,
        in directory: URL,
        data: Data? = nil,
        modifiedAt: Date? = nil
    ) throws {
        let url = directory.appendingPathComponent(filename)
        try (data ?? makeIPSData()).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    private func makeIPSData(
        bundleID: String = "com.izual.Easydict",
        bugType: String = "309",
        body: String = "{\"uptime\":123}"
    )
        -> Data {
        let header = "{\"app_name\":\"Easydict\",\"bundleID\":\"\(bundleID)\",\"bug_type\":\"\(bugType)\"}"
        return Data("\(header)\n\(body)\n".utf8)
    }
}
