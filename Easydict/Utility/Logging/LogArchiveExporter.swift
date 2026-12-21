//
//  LogArchiveExporter.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/09.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import ZipArchive

// MARK: - LogArchiveExporter

/// Exports log directories into zip archives whose entries are wrapped in a matching top-level folder.
struct LogArchiveExporter {
    // MARK: Internal

    /// Builds the dot-separated archive base name (and root folder name), e.g. `Easydict.log.2026-11-23.10-36-27-839`.
    func archiveBaseName(
        appName: String,
        date: Date = Date(),
        timeZone: TimeZone = .current
    )
        -> String {
        let sanitizedAppName = sanitizeAppName(appName, fallback: "Easydict")
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        dateFormatter.calendar = calendar
        dateFormatter.timeZone = timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd.HH-mm-ss-SSS"
        let timestamp = dateFormatter.string(from: date)
        return "\(sanitizedAppName).log.\(timestamp)"
    }

    /// Compresses `sourceDirectory` into `<destinationDirectory>/<archiveBaseName>.zip`,
    /// wrapping all entries under a single root folder named `<archiveBaseName>`.
    func exportDirectory(
        _ sourceDirectory: URL,
        to destinationDirectory: URL,
        appName: String,
        date: Date = Date(),
        timeZone: TimeZone = .current,
        settings: DiagnosticSettings? = nil
    )
        -> URL? {
        let rootFolderName = archiveBaseName(appName: appName, date: date, timeZone: timeZone)
        let zipURL = destinationDirectory.appendingPathComponent("\(rootFolderName).zip", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let settings, let data = try? encoder.encode(settings),
           createZipArchive(at: zipURL, from: sourceDirectory, rootFolderName: rootFolderName, settings: data) {
            return zipURL
        }
        // A failed snapshot must not prevent exporting the original logs.
        guard createZipArchive(at: zipURL, from: sourceDirectory, rootFolderName: rootFolderName) else {
            return nil
        }
        return zipURL
    }

    /// Creates a zip archive at `zipURL` containing the contents of `sourceDirectory` nested inside `rootFolderName`.
    func createZipArchive(
        at zipURL: URL,
        from sourceDirectory: URL,
        rootFolderName: String,
        settings: Data? = nil
    )
        -> Bool {
        guard !rootFolderName.isEmpty, !rootFolderName.contains("/") else {
            return false
        }

        let fileManager = FileManager()
        let sourcePath = sourceDirectory.path(percentEncoded: false)
        var sourceIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourcePath, isDirectory: &sourceIsDirectory),
              sourceIsDirectory.boolValue
        else {
            return false
        }

        let destinationDirectory = zipURL.deletingLastPathComponent()
        try? fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        let zipPath = zipURL.path(percentEncoded: false)
        let standardizedZipPath = zipURL.standardizedFileURL.path(percentEncoded: false)

        let archive = SSZipArchive(path: zipPath)
        guard archive.open() else {
            return false
        }

        let relativePaths = (fileManager.enumerator(atPath: sourcePath)?.allObjects as? [String]) ?? []
        var success = true
        var wroteEntry = false

        for relativePath in relativePaths {
            // Reserve the diagnostic entry, even if a stale file exists on disk.
            if relativePath == "settings.json" { continue }
            let fullPath = (sourcePath as NSString).appendingPathComponent(relativePath)
            let standardizedFullPath = URL(fileURLWithPath: fullPath).standardizedFileURL.path(percentEncoded: false)
            if standardizedFullPath == standardizedZipPath {
                continue
            }

            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDirectory) else {
                continue
            }

            let entryName = (rootFolderName as NSString).appendingPathComponent(relativePath)
            if !isDirectory.boolValue {
                success = archive.writeFile(atPath: fullPath, withFileName: entryName, withPassword: nil) && success
                wroteEntry = true
            } else if fileManager.enumerator(atPath: fullPath)?.nextObject() == nil {
                success = archive.writeFolder(atPath: fullPath, withFolderName: entryName, withPassword: nil) && success
                wroteEntry = true
            }
        }

        if let settings {
            success = archive.write(settings, filename: rootFolderName + "/settings.json", withPassword: nil) && success
            wroteEntry = true
        }
        if !wroteEntry {
            success = archive
                .writeFolder(atPath: sourcePath, withFolderName: rootFolderName, withPassword: nil) && success
        }

        let closed = archive.close()
        let succeeded = success && closed
        if !succeeded {
            try? fileManager.removeItem(atPath: zipPath)
        }
        return succeeded
    }

    // MARK: Private

    private func sanitizeAppName(_ appName: String, fallback: String) -> String {
        let components = appName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard !components.isEmpty else {
            return fallback
        }
        return components.joined(separator: ".")
    }
}
