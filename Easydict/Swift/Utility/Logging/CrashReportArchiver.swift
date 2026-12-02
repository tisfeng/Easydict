//
//  CrashReportArchiver.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/03.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CrashReportArchiver

/// Archives macOS `.ips` diagnostic reports matching this app's bundle identifier into the app's Crash directory.
final class CrashReportArchiver: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        sourceDirectories: [URL]? = nil,
        destinationDirectory: URL = AppPathManager.current.crashLogDirectory,
        bundleIdentifier: String = AppPathManager.current.bundleIdentifier,
        maxRetainedReports: Int = 30,
        fileManager: FileManager = .default
    ) {
        if let sourceDirectories {
            self.sourceDirectories = sourceDirectories
        } else {
            let diagnosticReports = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
            self.sourceDirectories = [
                diagnosticReports,
                diagnosticReports.appendingPathComponent("Retired", isDirectory: true),
            ]
        }
        self.destinationDirectory = destinationDirectory
        self.bundleIdentifier = bundleIdentifier
        self.maxRetainedReports = max(0, maxRetainedReports)
        self.fileManager = fileManager
    }

    // MARK: Internal

    /// Shared archiver used across launch recovery and log export actions.
    static let shared = CrashReportArchiver()

    /// Scans system diagnostic directories and copies new `.ips` reports for this app into `destinationDirectory`.
    ///
    /// - Returns: The number of newly archived reports.
    @discardableResult
    func archiveSystemCrashReports() -> Int {
        lock.withLock {
            archiveReportsLocked()
        }
    }

    // MARK: Private

    private struct IPSHeader: Decodable {
        let bundleID: String?
    }

    private struct ReportEntry {
        let url: URL
        let modificationDate: Date
    }

    private let sourceDirectories: [URL]
    private let destinationDirectory: URL
    private let bundleIdentifier: String
    private let maxRetainedReports: Int
    private let fileManager: FileManager
    private let lock = NSLock()
    private let maxHeaderLineBytes = 65_536

    private func archiveReportsLocked() -> Int {
        guard !bundleIdentifier.isEmpty, !isSymbolicLink(at: destinationDirectory) else {
            return 0
        }

        let candidates = collectNewestMatchingReports()
        var archivedCount = 0

        for candidate in candidates {
            let destinationURL = destinationDirectory.appendingPathComponent(
                candidate.url.lastPathComponent,
                isDirectory: false
            )
            if copyReportAtomically(from: candidate.url, to: destinationURL) {
                archivedCount += 1
            }
        }

        pruneArchivedReports()
        return archivedCount
    }

    private func collectNewestMatchingReports() -> [ReportEntry] {
        guard maxRetainedReports > 0 else { return [] }

        var seenFilenames = Set<String>()
        var matchingReports: [ReportEntry] = []

        for sourceDirectory in sourceDirectories {
            guard !isSymbolicLink(at: sourceDirectory) else { continue }
            guard let candidates = try? fileManager.contentsOfDirectory(
                at: sourceDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
            ) else {
                continue
            }

            for sourceURL in candidates {
                let filename = sourceURL.lastPathComponent
                guard !seenFilenames.contains(filename), shouldArchiveReport(at: sourceURL) else {
                    continue
                }
                seenFilenames.insert(filename)
                let values = try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey])
                let modificationDate = values?.contentModificationDate ?? .distantPast
                matchingReports.append(ReportEntry(url: sourceURL, modificationDate: modificationDate))
            }
        }

        let sortedReports = matchingReports.sorted { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }
        return Array(sortedReports.prefix(maxRetainedReports))
    }

    private func shouldArchiveReport(at url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "ips" else { return false }
        guard !isSymbolicLink(at: url), isRegularFile(at: url) else { return false }
        guard let header = readIPSHeader(at: url) else { return false }
        return header.bundleID == bundleIdentifier
    }

    private func readIPSHeader(at url: URL) -> IPSHeader? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let chunk = try? handle.read(upToCount: maxHeaderLineBytes), !chunk.isEmpty else {
            return nil
        }

        let firstLineData: Data
        if let newlineIndex = chunk.firstIndex(of: 0x0A) {
            firstLineData = chunk[..<newlineIndex]
        } else {
            firstLineData = chunk
        }
        guard !firstLineData.isEmpty else {
            return nil
        }

        return try? JSONDecoder().decode(IPSHeader.self, from: firstLineData)
    }

    private func copyReportAtomically(from sourceURL: URL, to destinationURL: URL) -> Bool {
        guard !isSymbolicLink(at: destinationURL) else { return false }

        if fileManager.fileExists(atPath: destinationURL.path) {
            if isNonEmptyRegularFile(at: destinationURL) {
                return false
            }
            guard isRegularFile(at: destinationURL) else {
                return false
            }
            try? fileManager.removeItem(at: destinationURL)
        }

        do {
            try fileManager.createDirectory(
                at: destinationDirectory,
                withIntermediateDirectories: true
            )
            let tempURL = destinationDirectory.appendingPathComponent(
                ".\(sourceURL.lastPathComponent).\(UUID().uuidString).tmp",
                isDirectory: false
            )
            do {
                try fileManager.copyItem(at: sourceURL, to: tempURL)
                try fileManager.moveItem(at: tempURL, to: destinationURL)
                return true
            } catch {
                try? fileManager.removeItem(at: tempURL)
                return false
            }
        } catch {
            NSLog(
                "[CrashReportArchiver] Failed to archive %@: %@",
                sourceURL.lastPathComponent,
                String(describing: error)
            )
            return false
        }
    }

    private func pruneArchivedReports() {
        guard !isSymbolicLink(at: destinationDirectory) else { return }
        guard let items = try? fileManager.contentsOfDirectory(
            at: destinationDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return
        }

        let reports: [ReportEntry] = items.compactMap { url in
            guard url.pathExtension.lowercased() == "ips" else { return nil }
            guard !isSymbolicLink(at: url), isRegularFile(at: url) else { return nil }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            let modificationDate = values?.contentModificationDate ?? .distantPast
            return ReportEntry(url: url, modificationDate: modificationDate)
        }

        guard reports.count > maxRetainedReports else { return }

        let sortedReports = reports.sorted { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }

        for obsoleteReport in sortedReports.dropFirst(maxRetainedReports) {
            try? fileManager.removeItem(at: obsoleteReport.url)
        }
    }

    private func isSymbolicLink(at url: URL) -> Bool {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private func isRegularFile(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true
    }

    private func isNonEmptyRegularFile(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }
}
