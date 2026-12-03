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

        let reportData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"faultingThread\":0,\"termination\":{\"code\":6}}"
        )
        let sourceURL = sandbox.primarySource.appendingPathComponent("Easydict-2026-12-03-000100.ips")
        try reportData.write(to: sourceURL, options: .atomic)

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == 1)

        let archivedURL = sandbox.destination.appendingPathComponent("Easydict-2026-12-03-000100.ips")
        #expect(try Data(contentsOf: archivedURL) == reportData)
    }

    @Test("Filters out IPS reports belonging to other bundle identifiers", .tags(.utilities, .unit))
    func testFiltersOutOtherBundleIdentifiers() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let matchingURL = sandbox.primarySource.appendingPathComponent("Easydict-match.ips")
        let debugURL = sandbox.primarySource.appendingPathComponent("Easydict-debug.ips")
        let thirdPartyURL = sandbox.primarySource.appendingPathComponent("TextEdit.ips")

        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309").write(to: matchingURL)
        try makeIPSData(bundleID: "com.izual.Easydict-debug", bugType: "309").write(to: debugURL)
        try makeIPSData(bundleID: "com.apple.TextEdit", bugType: "309").write(to: thirdPartyURL)

        let archiver = makeArchiver(sandbox: sandbox, sourceDirectories: [sandbox.primarySource])
        #expect(archiver.archiveSystemCrashReports() == 1)

        let files = try FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path)
        #expect(files == ["Easydict-match.ips"])
    }

    @Test("Scans primary and Retired directories with deduplication and newer tie-breaking", .tags(.utilities, .unit))
    func testScansPrimaryAndRetiredDirectoriesWithDeduplication() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let olderPrimaryData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"source\":\"primary-old\"}"
        )
        let newerRetiredData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"source\":\"retired-new\"}"
        )
        let tiePrimaryData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"source\":\"primary-tie\"}"
        )
        let tieRetiredData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"source\":\"retired-tie\"}"
        )
        let reportBData = makeIPSData(
            bundleID: "com.izual.Easydict",
            bugType: "309",
            body: "{\"source\":\"retired-b\"}"
        )

        let olderPrimaryURL = sandbox.primarySource.appendingPathComponent("Easydict-A.ips")
        let newerRetiredURL = sandbox.retiredSource.appendingPathComponent("Easydict-A.ips")
        let tiePrimaryURL = sandbox.primarySource.appendingPathComponent("Easydict-Tie.ips")
        let tieRetiredURL = sandbox.retiredSource.appendingPathComponent("Easydict-Tie.ips")
        let reportBURL = sandbox.retiredSource.appendingPathComponent("Easydict-B.ips")

        try olderPrimaryData.write(to: olderPrimaryURL)
        try newerRetiredData.write(to: newerRetiredURL)
        try tiePrimaryData.write(to: tiePrimaryURL)
        try tieRetiredData.write(to: tieRetiredURL)
        try reportBData.write(to: reportBURL)

        try FileManager.default.setAttributes([.modificationDate: baseDate], ofItemAtPath: olderPrimaryURL.path)
        try FileManager.default.setAttributes(
            [.modificationDate: baseDate.addingTimeInterval(60)],
            ofItemAtPath: newerRetiredURL.path
        )
        try FileManager.default.setAttributes([.modificationDate: baseDate], ofItemAtPath: tiePrimaryURL.path)
        try FileManager.default.setAttributes([.modificationDate: baseDate], ofItemAtPath: tieRetiredURL.path)

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == 3)
        #expect(archiver.archiveSystemCrashReports() == 0)

        let files = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(files == ["Easydict-A.ips", "Easydict-Tie.ips", "Easydict-B.ips"])
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent("Easydict-A.ips")) == newerRetiredData)
        #expect(try Data(contentsOf: sandbox.destination.appendingPathComponent("Easydict-Tie.ips")) == tiePrimaryData)
    }

    @Test("Archives all matching diagnostic IPS types regardless of bug type", .tags(.utilities, .unit))
    func testArchivesAllMatchingDiagnosticTypes() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: sandbox.primarySource.appendingPathComponent("Easydict-crash.ips"))
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "288")
            .write(to: sandbox.primarySource.appendingPathComponent("ExcUserFault_Easydict.ips"))

        let archiver = makeArchiver(sandbox: sandbox, sourceDirectories: [sandbox.primarySource])
        #expect(archiver.archiveSystemCrashReports() == 2)

        let files = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(files == ["Easydict-crash.ips", "ExcUserFault_Easydict.ips"])
    }

    @Test("Ignores non-IPS files, malformed headers, empty files, and direct symlinks", .tags(.utilities, .unit))
    func testIgnoresNonIPSFilesMalformedHeadersEmptyFilesAndSymlinks() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: sandbox.primarySource.appendingPathComponent("ignored.diag"))
        try Data("not json\n{}".utf8)
            .write(to: sandbox.primarySource.appendingPathComponent("malformed.ips"))
        try Data()
            .write(to: sandbox.primarySource.appendingPathComponent("empty.ips"))

        let realOutsideReport = sandbox.root.appendingPathComponent("outside.ips")
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309").write(to: realOutsideReport)
        let symlinkReport = sandbox.primarySource.appendingPathComponent("symlink.ips")
        try FileManager.default.createSymbolicLink(at: symlinkReport, withDestinationURL: realOutsideReport)

        let outsideDirectory = sandbox.root.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: outsideDirectory.appendingPathComponent("from-symlinked-dir.ips"))
        let symlinkedSourceDir = sandbox.root.appendingPathComponent("symlinked-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkedSourceDir, withDestinationURL: outsideDirectory)

        let archiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [sandbox.primarySource, symlinkedSourceDir]
        )

        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.destination.path))
    }

    @Test("Rejects parent symlink ancestors for both source and destination directories", .tags(.utilities, .unit))
    func testRejectsParentSymbolicLinksForSourceAndDestination() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        // 1. Symlinked parent directory under destination (`logs/app -> externalAppDir`)
        let externalAppDir = sandbox.root.appendingPathComponent("external-app", isDirectory: true)
        let externalCrashDir = externalAppDir.appendingPathComponent("Crash", isDirectory: true)
        try FileManager.default.createDirectory(at: externalCrashDir, withIntermediateDirectories: true)

        let external1 = externalCrashDir.appendingPathComponent("ext-1.ips")
        let external2 = externalCrashDir.appendingPathComponent("ext-2.ips")
        let external3 = externalCrashDir.appendingPathComponent("ext-3.ips")
        let extData1 = makeIPSData(bundleID: "com.other.App", bugType: "309", body: "{\"id\":1}")
        let extData2 = makeIPSData(bundleID: "com.other.App", bugType: "309", body: "{\"id\":2}")
        let extData3 = makeIPSData(bundleID: "com.other.App", bugType: "309", body: "{\"id\":3}")
        try extData1.write(to: external1)
        try extData2.write(to: external2)
        try extData3.write(to: external3)

        let logsDir = sandbox.root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let appSymlink = logsDir.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: appSymlink, withDestinationURL: externalAppDir)
        let symlinkParentDestination = appSymlink.appendingPathComponent("Crash", isDirectory: true)

        // Empty source scan must not prune external files
        let emptySourceArchiver = makeArchiver(
            sandbox: sandbox,
            destinationDirectory: symlinkParentDestination,
            maxRetainedReports: 1
        )
        #expect(emptySourceArchiver.archiveSystemCrashReports() == 0)

        // Non-empty source scan must neither write into nor prune external files
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: sandbox.primarySource.appendingPathComponent("Easydict-new.ips"))
        #expect(emptySourceArchiver.archiveSystemCrashReports() == 0)

        let externalFiles = try Set(FileManager.default.contentsOfDirectory(atPath: externalCrashDir.path))
        #expect(externalFiles == ["ext-1.ips", "ext-2.ips", "ext-3.ips"])
        #expect(try Data(contentsOf: external1) == extData1)
        #expect(try Data(contentsOf: external2) == extData2)
        #expect(try Data(contentsOf: external3) == extData3)

        // 2. Destination `Crash` itself is a symlink
        let directSymlinkDest = sandbox.root.appendingPathComponent("Crash-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: directSymlinkDest, withDestinationURL: externalCrashDir)
        let directSymlinkArchiver = makeArchiver(
            sandbox: sandbox,
            destinationDirectory: directSymlinkDest,
            maxRetainedReports: 1
        )
        #expect(directSymlinkArchiver.archiveSystemCrashReports() == 0)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: externalCrashDir.path)) == [
            "ext-1.ips",
            "ext-2.ips",
            "ext-3.ips",
        ])

        // 3. Symlinked parent source (`DiagnosticReports -> realDiag/Retired`) prevents scanning `Retired`
        let realDiagParent = sandbox.root.appendingPathComponent("real-diag", isDirectory: true)
        let realRetired = realDiagParent.appendingPathComponent("Retired", isDirectory: true)
        try FileManager.default.createDirectory(at: realRetired, withIntermediateDirectories: true)
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: realRetired.appendingPathComponent("from-retired.ips"))

        let diagSymlink = sandbox.root.appendingPathComponent("DiagLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: diagSymlink, withDestinationURL: realDiagParent)
        let retiredUnderSymlink = diagSymlink.appendingPathComponent("Retired", isDirectory: true)

        let sourceSymlinkArchiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [diagSymlink, retiredUnderSymlink]
        )
        #expect(sourceSymlinkArchiver.archiveSystemCrashReports() == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.destination.path))
    }

    @Test("Prunes oldest archived IPS reports while preserving legacy log files", .tags(.utilities, .unit))
    func testPrunesOldestIPSReportsAndPreservesLegacyLogs() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let legacyData = Data("legacy crash log\nline 2\n".utf8)
        let legacyLogURL = sandbox.destination.appendingPathComponent("Crash(Signal) 2026-01-01 00:00:00.log")
        try legacyData.write(to: legacyLogURL)

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let preexistingURL = sandbox.destination.appendingPathComponent("r0-preexisting.ips")
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309").write(to: preexistingURL)
        try FileManager.default.setAttributes(
            [.modificationDate: baseDate.addingTimeInterval(-60)],
            ofItemAtPath: preexistingURL.path
        )

        let filenames = ["r1-oldest.ips", "r2-older.ips", "r3-newer.ips", "r4-newest.ips"]
        for (offset, name) in filenames.enumerated() {
            let sourceURL = sandbox.primarySource.appendingPathComponent(name)
            try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309").write(to: sourceURL)
            let timestamp = baseDate.addingTimeInterval(TimeInterval(offset * 60))
            try FileManager.default.setAttributes(
                [.modificationDate: timestamp],
                ofItemAtPath: sourceURL.path
            )
        }

        let archiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [sandbox.primarySource],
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
        #expect(try Data(contentsOf: legacyLogURL) == legacyData)
    }

    @Test("Skips older source reports when destination already holds newer reports", .tags(.utilities, .unit))
    func testDoesNotReCopyOlderSourceReportsWhenDestinationHasNewer() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let newerData1 = makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"n\":1}")
        let newerData2 = makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"n\":2}")
        let dest1 = sandbox.destination.appendingPathComponent("dest-newer-1.ips")
        let dest2 = sandbox.destination.appendingPathComponent("dest-newer-2.ips")
        try newerData1.write(to: dest1)
        try newerData2.write(to: dest2)
        try FileManager.default.setAttributes(
            [.modificationDate: baseDate.addingTimeInterval(120)],
            ofItemAtPath: dest1.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: baseDate.addingTimeInterval(180)],
            ofItemAtPath: dest2.path
        )

        let olderSource = sandbox.primarySource.appendingPathComponent("source-older.ips")
        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"n\":0}").write(to: olderSource)
        try FileManager.default.setAttributes([.modificationDate: baseDate], ofItemAtPath: olderSource.path)

        let archiver = makeArchiver(
            sandbox: sandbox,
            sourceDirectories: [sandbox.primarySource],
            maxRetainedReports: 2
        )

        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(archiver.archiveSystemCrashReports() == 0)

        let files = try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path))
        #expect(files == ["dest-newer-1.ips", "dest-newer-2.ips"])
        #expect(try Data(contentsOf: dest1) == newerData1)
        #expect(try Data(contentsOf: dest2) == newerData2)
    }

    @Test("Handles zero maxRetainedReports and empty bundleIdentifier safely", .tags(.utilities, .unit))
    func testZeroMaxRetainedAndEmptyBundleIdentifier() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let legacyData = Data("legacy".utf8)
        let legacyURL = sandbox.destination.appendingPathComponent("Crash(Signal) 2026-01-01 00:00:00.log")
        try legacyData.write(to: legacyURL)

        let existing1 = sandbox.destination.appendingPathComponent("existing-1.ips")
        let existing2 = sandbox.destination.appendingPathComponent("existing-2.ips")
        let existingData1 = makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"e\":1}")
        let existingData2 = makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"e\":2}")
        try existingData1.write(to: existing1)
        try existingData2.write(to: existing2)

        try makeIPSData(bundleID: "com.izual.Easydict", bugType: "309")
            .write(to: sandbox.primarySource.appendingPathComponent("source.ips"))

        // Empty bundleIdentifier: neither copies nor prunes
        let emptyBundleArchiver = makeArchiver(
            sandbox: sandbox,
            bundleIdentifier: "",
            maxRetainedReports: 1
        )
        #expect(emptyBundleArchiver.archiveSystemCrashReports() == 0)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path)) == [
            "Crash(Signal) 2026-01-01 00:00:00.log",
            "existing-1.ips",
            "existing-2.ips",
        ])
        #expect(try Data(contentsOf: existing1) == existingData1)
        #expect(try Data(contentsOf: existing2) == existingData2)

        // maxRetainedReports == 0: returns 0, prunes .ips, preserves legacy .log
        let zeroRetentionArchiver = makeArchiver(sandbox: sandbox, maxRetainedReports: 0)
        #expect(zeroRetentionArchiver.archiveSystemCrashReports() == 0)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: sandbox.destination.path)) == [
            "Crash(Signal) 2026-01-01 00:00:00.log",
        ])
        #expect(try Data(contentsOf: legacyURL) == legacyData)
    }

    @Test("Replaces zero-byte leftover destination file atomically", .tags(.utilities, .unit))
    func testReplacesZeroByteDestinationFile() throws {
        let sandbox = try makeSandbox()
        defer { cleanupSandbox(sandbox) }

        try FileManager.default.createDirectory(at: sandbox.destination, withIntermediateDirectories: true)
        let filename = "Easydict-zero.ips"
        let destURL = sandbox.destination.appendingPathComponent(filename)
        try Data().write(to: destURL)

        let sourceData = makeIPSData(bundleID: "com.izual.Easydict", bugType: "309", body: "{\"ok\":true}")
        try sourceData.write(to: sandbox.primarySource.appendingPathComponent(filename))

        let archiver = makeArchiver(sandbox: sandbox)
        #expect(archiver.archiveSystemCrashReports() == 1)
        #expect(archiver.archiveSystemCrashReports() == 0)
        #expect(try Data(contentsOf: destURL) == sourceData)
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
        bundleIdentifier: String = "com.izual.Easydict",
        maxRetainedReports: Int = 30
    )
        -> CrashReportArchiver {
        CrashReportArchiver(
            sourceDirectories: sourceDirectories ?? [sandbox.primarySource, sandbox.retiredSource],
            trustedSourceRoot: sandbox.root,
            destinationDirectory: destinationDirectory ?? sandbox.destination,
            trustedDestinationRoot: sandbox.root,
            bundleIdentifier: bundleIdentifier,
            maxRetainedReports: maxRetainedReports
        )
    }

    private func cleanupSandbox(_ sandbox: Sandbox) {
        try? FileManager.default.removeItem(at: sandbox.root)
    }

    private func makeIPSData(
        bundleID: String,
        bugType: String,
        body: String = "{\"uptime\":123}"
    )
        -> Data {
        let header = "{\"app_name\":\"Easydict\",\"bundleID\":\"\(bundleID)\",\"bug_type\":\"\(bugType)\"}"
        return Data("\(header)\n\(body)\n".utf8)
    }
}
