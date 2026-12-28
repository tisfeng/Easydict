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
        guard !rootFolderName.isEmpty,
              rootFolderName != ".", rootFolderName != "..",
              !rootFolderName.contains("/"), !rootFolderName.contains("\\"),
              let root = try? sourceDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              root.isDirectory == true, root.isSymbolicLink == false else {
            return false
        }

        let manager = FileManager.default
        let source = sourceDirectory.standardizedFileURL
        let destination = zipURL.standardizedFileURL
        let parent = destination.deletingLastPathComponent()
        guard let sourcePath = canonicalPath(source) else { return false }
        let prefix = sourcePath + "/"
        if let parentPath = canonicalPath(parent),
           parentPath == sourcePath || parentPath.hasPrefix(prefix) {
            return false
        }

        let partial = parent.appending(component: ".easydict-log-export-\(UUID().uuidString).zip")
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            return false
        }
        defer { try? manager.removeItem(at: partial) }
        guard let parentPath = canonicalPath(parent),
              parentPath != sourcePath, !parentPath.hasPrefix(prefix) else { return false }

        let archive = SSZipArchive(path: partial.path)
        guard archive.open() else { return false }

        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        let entries = manager.enumerator(at: source, includingPropertiesForKeys: keys)
        var success = entries != nil && archive.writeFolder(
            atPath: sourcePath,
            withFolderName: rootFolderName,
            withPassword: nil
        )
        while success, let entry = entries?.nextObject() as? URL {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)) else {
                success = false
                break
            }
            // URL enumeration does not descend into symbolic links.
            if values.isSymbolicLink == true { continue }
            guard let path = canonicalPath(entry), path.hasPrefix(prefix) else {
                success = false
                break
            }
            let relativePath = String(path.dropFirst(prefix.count))
            // Reserve the diagnostic entry, even if a stale file or directory exists on disk.
            if relativePath == "settings.json" {
                if values.isDirectory == true { entries?.skipDescendants() }
                continue
            }
            let name = rootFolderName + "/" + relativePath
            if values.isDirectory == true {
                success = archive.writeFolder(atPath: path, withFolderName: name, withPassword: nil)
            } else if values.isRegularFile == true {
                success = archive.writeFile(atPath: path, withFileName: name, withPassword: nil)
            }
        }
        if success, let settings {
            let settingsFile = manager.temporaryDirectory
                .appending(component: ".easydict-settings-\(UUID().uuidString).json")
            defer { try? manager.removeItem(at: settingsFile) }
            do {
                try settings.write(to: settingsFile, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settingsFile.path)
                success = archive.writeFile(
                    atPath: settingsFile.path,
                    withFileName: rootFolderName + "/settings.json",
                    withPassword: nil
                )
            } catch {
                success = false
            }
        }
        guard archive.close(), success else { return false }
        do {
            try manager.moveItem(at: partial, to: destination)
            return true
        } catch {
            return false
        }
    }

    // MARK: Private

    private func canonicalPath(_ url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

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
