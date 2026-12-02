//
//  CrashReportArchiverTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/03.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import Testing

@testable import Easydict

// MARK: - CrashReportArchiverTests

@Suite("Crash Report Archiver", .tags(.utilities, .unit))
struct CrashReportArchiverTests {
    // MARK: Internal

    @Test("Archives matching IPS reports and preserves full contents", .tags(.utilities, .unit))
    func testArchivesMatchingIPSReportsAndPreservesContents() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let reportContent = makeIPSContent(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"faultingThread\":0,\"termination\":{\"code\":6}}"
        )
        let sourceURL = sandbox.primarySource.appendingPathComponent("Easydict-2026-12-03-000100.ips")
        try reportContent.write(to: sourceURL, atomically: true, encoding: .utf8)

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource, sandbox.retiredSource],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict"
        )

        let archivedCount = archiver.archiveSystemCrashReports()
        #expect(archivedCount == 1)

        let archivedURL = sandbox.destination.appendingPathComponent("Easydict-2026-12-03-000100.ips")
        #expect(try String(contentsOf: archivedURL, encoding: .utf8) == reportContent)
    }

    @Test("Filters out IPS reports belonging to other bundle identifiers", .tags(.utilities, .unit))
    func testFiltersOutOtherBundleIdentifiers() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let matchingURL = sandbox.primarySource.appendingPathComponent("Easydict-match.ips")
        let debugURL = sandbox.primarySource.appendingPathComponent("Easydict-debug.ips")
        let thirdPartyURL = sandbox.primarySource.appendingPathComponent("TextEdit.ips")

        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: matchingURL, atomically: true, encoding: .utf8)
        try makeIPSContent(bundleID: "com.izual.Easydict-debug", bugType: "309")
            .write(to: debugURL, atomically: true, encoding: .utf8)
        try makeIPSContent(bundleID: "com.apple.TextEdit", bugType: "309")
            .write(to: thirdPartyURL, atomically: true, encoding: .utf8)

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict"
        )

        #expect(archiver.archiveSystemCrashReports() == 1)

        let files = try FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path)
        #expect(files == ["Easydict-match.ips"])
    }

    @Test("Scans primary and Retired directories with deduplication", .tags(.utilities, .unit))
    func testScansPrimaryAndRetiredDirectoriesWithDeduplication() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let reportA = makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
        let reportB = makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")

        try reportA.write(
            to: sandbox.primarySource.appendingPathComponent("Easydict-A.ips"),
            atomically: true,
            encoding: .utf8
        )
        try reportA.write(
            to: sandbox.retiredSource.appendingPathComponent("Easydict-A.ips"),
            atomically: true,
            encoding: .utf8
        )
        try reportB.write(
            to: sandbox.retiredSource.appendingPathComponent("Easydict-B.ips"),
            atomically: true,
            encoding: .utf8
        )

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource, sandbox.retiredSource],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict"
        )

        #expect(archiver.archiveSystemCrashReports() == 2)
        #expect(archiver.archiveSystemCrashReports() == 0)

        let files = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(files == ["Easydict-A.ips", "Easydict-B.ips"])
    }

    @Test("Archives all matching diagnostic IPS types regardless of bug type", .tags(.utilities, .unit))
    func testArchivesAllMatchingDiagnosticTypes() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(
                to: sandbox.primarySource.appendingPathComponent("Easydict-crash.ips"),
                atomically: true,
                encoding: .utf8
            )
        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "288")
            .write(
                to: sandbox.primarySource.appendingPathComponent("ExcUserFault_Easydict.ips"),
                atomically: true,
                encoding: .utf8
            )

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict"
        )

        #expect(archiver.archiveSystemCrashReports() == 2)
        let files = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(files == ["Easydict-crash.ips", "ExcUserFault_Easydict.ips"])
    }

    @Test("Ignores non-IPS files, malformed headers, empty files, and symlinks", .tags(.utilities, .unit))
    func testIgnoresNonIPSFilesMalformedHeadersEmptyFilesAndSymlinks() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(
                to: sandbox.primarySource.appendingPathComponent("ignored.diag"),
                atomically: true,
                encoding: .utf8
            )
        try "not json\n{}".write(
            to: sandbox.primarySource.appendingPathComponent("malformed.ips"),
            atomically: true,
            encoding: .utf8
        )
        try "".write(
            to: sandbox.primarySource.appendingPathComponent("empty.ips"),
            atomically: true,
            encoding: .utf8
        )

        let realOutsideReport = sandbox.root.appendingPathComponent("outside.ips")
        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: realOutsideReport, atomically: true, encoding: .utf8)
        let symlinkReport = sandbox.primarySource.appendingPathComponent("symlink.ips")
        try FileManager.default.createSymbolicLink(at: symlinkReport, withDestinationURL: realOutsideReport)

        let outsideDirectory = sandbox.root.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(
                to: outsideDirectory.appendingPathComponent("from-symlinked-dir.ips"),
                atomically: true,
                encoding: .utf8
            )
        let symlinkedSourceDir = sandbox.root.appendingPathComponent("symlinked-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkedSourceDir, withDestinationURL: outsideDirectory)

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource, symlinkedSourceDir],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict"
        )

        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.destination.path))
    }

    @Test("Prunes oldest archived IPS reports while preserving legacy log files", .tags(.utilities, .unit))
    func testPrunesOldestIPSReportsAndPreservesLegacyLogs() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let legacyLogURL = sandbox.destination.appendingPathComponent("Crash(Signal) 2026-01-01 00:00:00.log")
        try "legacy crash log".write(to: legacyLogURL, atomically: true, encoding: .utf8)

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let preexistingURL = sandbox.destination.appendingPathComponent("r0-preexisting.ips")
        try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: preexistingURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: baseDate.addingTimeInterval(-60)],
            ofItemAtPath: preexistingURL.path
        )

        let filenames = ["r1-oldest.ips", "r2-older.ips", "r3-newer.ips", "r4-newest.ips"]
        for (offset, name) in filenames.enumerated() {
            let sourceURL = sandbox.primarySource.appendingPathComponent(name)
            try makeIPSContent(bundleID: "com.izual.Easydict", bugType: "309")
                .write(to: sourceURL, atomically: true, encoding: .utf8)
            let timestamp = baseDate.addingTimeInterval(TimeInterval(offset * 60))
            try FileManager.default.setAttributes(
                [.modificationDate: timestamp],
                ofItemAtPath: sourceURL.path
            )
        }

        let archiver = CrashReportArchiver(
            sourceDirectories: [sandbox.primarySource],
            destinationDirectory: sandbox.destination,
            bundleIdentifier: "com.izual.Easydict",
            maxRetainedReports: 2
        )

        #expect(archiver.archiveSystemCrashReports() == 2)
        #expect(archiver.archiveSystemCrashReports() == 0)

        let remainingFiles = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(remainingFiles == [
            "Crash(Signal) 2026-01-01 00:00:00.log",
            "r3-newer.ips",
            "r4-newest.ips",
        ])
    }

    // MARK: Private

    private struct Sandbox {
        let root: URL
        let primarySource: URL
        let retiredSource: URL
        let destination: URL
    }

    private func makeSandbox() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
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

    private func cleanupSandbox(_ sandbox: Sandbox) {
        try? FileManager.default.removeItem(at: sandbox.root)
    }

    private func makeIPSContent(
        bundleID: String,
        bugType: String,
        body: String = "{\"uptime\":123}"
    )
        -> String {
        let header = "{\"app_name\":\"Easydict\",\"bundleID\":\"\(bundleID)\",\"bug_type\":\"\(bugType)\"}"
        return "\(header)\n\(body)\n"
    }
}
