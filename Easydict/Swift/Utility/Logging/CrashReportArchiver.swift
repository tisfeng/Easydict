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
        trustedSourceRoot: URL? = nil,
        destinationDirectory: URL? = nil,
        trustedDestinationRoot: URL? = nil,
        bundleIdentifier: String = AppPathManager.current.bundleIdentifier,
        maxRetainedReports: Int = 30,
        fileManager: FileManager = .default
    ) {
        if let sourceDirectories {
            self.sourceDirectories = sourceDirectories
            self.trustedSourceRoot = trustedSourceRoot
        } else {
            let resolvedLogsRoot = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs", isDirectory: true)
                .resolvingSymlinksInPath()
            let diagnosticReports = resolvedLogsRoot
                .appendingPathComponent("DiagnosticReports", isDirectory: true)
            self.sourceDirectories = [
                diagnosticReports,
                diagnosticReports.appendingPathComponent("Retired", isDirectory: true),
            ]
            self.trustedSourceRoot = trustedSourceRoot ?? resolvedLogsRoot
        }

        if let destinationDirectory {
            self.destinationDirectory = destinationDirectory
            self.trustedDestinationRoot = trustedDestinationRoot
        } else {
            let pathManager = AppPathManager.current
            self.destinationDirectory = pathManager.crashLogDirectory
            self.trustedDestinationRoot = trustedDestinationRoot
                ?? pathManager.appSupportDirectory.deletingLastPathComponent().resolvingSymlinksInPath()
        }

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
        let archiveFilename: String
    }

    private let sourceDirectories: [URL]
    private let trustedSourceRoot: URL?
    private let destinationDirectory: URL
    private let trustedDestinationRoot: URL?
    private let bundleIdentifier: String
    private let maxRetainedReports: Int
    private let fileManager: FileManager
    private let lock = NSLock()
    private let maxHeaderLineBytes = 65_536

    private func archiveReportsLocked() -> Int {
        guard !bundleIdentifier.isEmpty,
              !hasSymbolicLink(in: destinationDirectory, under: trustedDestinationRoot) else {
            return 0
        }

        let existingReports = collectExistingArchivedReports()
        let sourceCandidates = collectMatchingSourceReports()
        var archivedCount = 0

        if maxRetainedReports > 0 {
            var combined = existingReports
            for (filename, entry) in sourceCandidates where combined[filename] == nil {
                combined[filename] = entry
            }

            let desiredFilenames = Set(
                sortReportsNewestFirst(Array(combined.values))
                    .prefix(maxRetainedReports)
                    .map(\.archiveFilename)
            )

            for candidate in sortReportsNewestFirst(Array(sourceCandidates.values)) {
                let filename = candidate.archiveFilename
                guard desiredFilenames.contains(filename), existingReports[filename] == nil else {
                    continue
                }
                let destinationURL = destinationDirectory.appendingPathComponent(filename, isDirectory: false)
                if copyReportAtomically(from: candidate.url, to: destinationURL) {
                    archivedCount += 1
                }
            }
        }

        pruneArchivedReports()
        return archivedCount
    }

    private func collectExistingArchivedReports() -> [String: ReportEntry] {
        guard !hasSymbolicLink(in: destinationDirectory, under: trustedDestinationRoot),
              let items = try? fileManager.contentsOfDirectory(
                  at: destinationDirectory,
                  includingPropertiesForKeys: [
                      .isRegularFileKey,
                      .isSymbolicLinkKey,
                      .fileSizeKey,
                      .contentModificationDateKey,
                  ],
                  options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
              ) else {
            return [:]
        }

        var existing: [String: ReportEntry] = [:]
        for url in items {
            guard !isSymbolicLink(at: url), isNonEmptyRegularFile(at: url) else { continue }
            let filename = archiveFilename(for: url)
            let archivedURL = renameArchivedReport(at: url, to: filename)
            guard url.pathExtension.lowercased() == "ips" else { continue }
            let values = try? archivedURL.resourceValues(forKeys: [.contentModificationDateKey])
            let modificationDate = values?.contentModificationDate ?? .distantPast
            if existing[filename] == nil || archivedURL.lastPathComponent == filename {
                existing[filename] = ReportEntry(
                    url: archivedURL, modificationDate: modificationDate, archiveFilename: filename
                )
            }
        }
        return existing
    }

    private func collectMatchingSourceReports() -> [String: ReportEntry] {
        var matchingReports: [String: ReportEntry] = [:]

        for sourceDirectory in sourceDirectories {
            guard !hasSymbolicLink(in: sourceDirectory, under: trustedSourceRoot) else { continue }
            guard let candidates = try? fileManager.contentsOfDirectory(
                at: sourceDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
            ) else {
                continue
            }

            for sourceURL in candidates {
                guard shouldArchiveReport(at: sourceURL) else { continue }
                let filename = archiveFilename(for: sourceURL)
                let values = try? sourceURL.resourceValues(forKeys: [.contentModificationDateKey])
                let modificationDate = values?.contentModificationDate ?? .distantPast
                let entry = ReportEntry(
                    url: sourceURL, modificationDate: modificationDate, archiveFilename: filename
                )

                if let existing = matchingReports[filename], existing.modificationDate >= entry.modificationDate {
                    continue
                }
                matchingReports[filename] = entry
            }
        }

        return matchingReports
    }

    private func archiveFilename(for url: URL) -> String {
        let filename = url.lastPathComponent
        let pattern: String
        let dateFormat: String
        switch url.pathExtension.lowercased() {
        case "ips":
            pattern = #"-([0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6})(?=\.(?i:ips)$)"#
            dateFormat = "yyyy-MM-dd-HHmmss"
        case "log":
            pattern = #"^Crash(?:\((?:Signal|Uncaught)\))? ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})(?=\.log$)"#
            dateFormat = "yyyy-MM-dd HH:mm:ss"
        default:
            return filename
        }
        guard let timestamp = filename.extract(withPattern: pattern),
              let normalized = timestamp.normalizedFileTimestamp(from: dateFormat),
              let range = filename.range(of: timestamp, options: .backwards) else {
            return filename
        }
        return filename.replacingCharacters(in: range, with: normalized)
    }

    /// Keep the old path if a normalized filename is already occupied or the move fails.
    private func renameArchivedReport(at url: URL, to filename: String) -> URL {
        guard filename != url.lastPathComponent else { return url }
        let destination = destinationDirectory.appendingPathComponent(filename, isDirectory: false)
        guard (try? fileManager.moveItem(at: url, to: destination)) != nil else { return url }
        return destination
    }

    private func sortReportsNewestFirst(_ reports: [ReportEntry]) -> [ReportEntry] {
        reports.sorted { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }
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
            let stagingDirectory = try fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: destinationDirectory,
                create: true
            )
            defer { try? fileManager.removeItem(at: stagingDirectory) }

            let stagedURL = stagingDirectory.appendingPathComponent(
                sourceURL.lastPathComponent,
                isDirectory: false
            )
            try fileManager.copyItem(at: sourceURL, to: stagedURL)
            try fileManager.moveItem(at: stagedURL, to: destinationURL)
            return true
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
        guard !hasSymbolicLink(in: destinationDirectory, under: trustedDestinationRoot) else { return }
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
            return ReportEntry(
                url: url, modificationDate: modificationDate, archiveFilename: url.lastPathComponent
            )
        }

        guard reports.count > maxRetainedReports else { return }

        let sortedReports = sortReportsNewestFirst(reports)
        for obsoleteReport in sortedReports.dropFirst(maxRetainedReports) {
            try? fileManager.removeItem(at: obsoleteReport.url)
        }
    }

    private func hasSymbolicLink(in targetURL: URL, under trustedRoot: URL?) -> Bool {
        let standardizedTarget = targetURL.standardizedFileURL

        if let root = trustedRoot?.standardizedFileURL {
            let rootPath = root.path
            let targetPath = standardizedTarget.path
            if targetPath == rootPath {
                return false
            }
            let prefix = rootPath == "/" ? "/" : rootPath + "/"
            guard targetPath.hasPrefix(prefix) else {
                return true
            }

            let relativePath = String(targetPath.dropFirst(prefix.count))
            var currentURL = root
            for component in relativePath.split(separator: "/") {
                currentURL.appendPathComponent(String(component), isDirectory: false)
                if isSymbolicLink(at: currentURL) {
                    return true
                }
            }
            return false
        }

        var ancestor = standardizedTarget
        while true {
            if isSymbolicLink(at: ancestor) {
                return true
            }
            guard ancestor.path != "/" else { return false }
            ancestor.deleteLastPathComponent()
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
