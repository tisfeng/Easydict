//
//  PluginInstaller.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import ZipArchive

// MARK: - PluginInstallError

enum PluginInstallError: Error, LocalizedError, Equatable, Sendable {
    case sourceNotFound(String)
    case invalidArchive(String)
    case unsafeArchiveEntry(String)
    case symlinkNotAllowed(String)
    case archiveTooLarge(bytes: Int, limit: Int)
    case tooManyEntries(count: Int, limit: Int)
    case fileTooLarge(path: String, bytes: Int, limit: Int)
    case missingManifest
    case invalidManifest(String)
    case missingEntryScript(String)
    case invalidEntryScript(String)
    case invalidIcon(String)
    case fileSystemError(String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .sourceNotFound(path):
            "Plugin source not found: \(path)"
        case let .invalidArchive(detail):
            "Invalid .edictplugin archive: \(detail)"
        case let .unsafeArchiveEntry(entry):
            "Rejected unsafe archive entry: \(entry)"
        case let .symlinkNotAllowed(path):
            "Symbolic links are not allowed in plugins: \(path)"
        case let .archiveTooLarge(bytes, limit):
            "Plugin package (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case let .tooManyEntries(count, limit):
            "Plugin package contains \(count) entries, exceeding the limit of \(limit)."
        case let .fileTooLarge(path, bytes, limit):
            "File '\(path)' (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case .missingManifest:
            "Plugin package is missing manifest.json."
        case let .invalidManifest(detail):
            detail
        case let .missingEntryScript(path):
            "Plugin entry script not found: \(path)"
        case let .invalidEntryScript(detail):
            "Invalid plugin entry script: \(detail)"
        case let .invalidIcon(detail):
            detail
        case let .fileSystemError(detail):
            "Plugin installation failed: \(detail)"
        }
    }
}

// MARK: - PluginPackageInspection

/// Validated pre-installation summary surfaced to callers (e.g. install confirmation UI).
struct PluginPackageInspection: Equatable, Sendable {
    let manifest: PluginManifest
    let sourceURL: URL
    let isArchive: Bool
    let iconData: Data?
    let requestedNetworkScopes: Set<PluginNetworkScope>
    let requiresLoopbackOrIntranetWarning: Bool
    let requiresDirectSecretReadWarning: Bool
}

// MARK: - PluginInstallLimits

struct PluginInstallLimits: Equatable, Sendable {
    static let `default` = PluginInstallLimits()

    var maxArchiveBytes = 10 * 1024 * 1024
    var maxExtractedTotalBytes = 20 * 1024 * 1024
    var maxSingleFileBytes = 5 * 1024 * 1024
    var maxEntryCount = 256
    var maxIconBytes = ServiceIcon.maxPluginIconBytes
    var maxIconPixelDimension = ServiceIcon.maxPluginIconPixelDimension
}

// MARK: - PluginInstaller

/// Handles safe inspection, transactional atomic installation/update of `.edictplugin` archives,
/// validation of local development folders, and package removal.
final class PluginInstaller: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        pathManager: AppPathManager = .current,
        fileManager: FileManager = .default,
        limits: PluginInstallLimits = .default
    ) {
        self.pathManager = pathManager
        self.fileManager = fileManager
        self.limits = limits
    }

    // MARK: Internal

    /// Inspects and validates either a `.edictplugin` ZIP archive or a local development folder
    /// without mutating `Plugins/`.
    func inspectPackage(at sourceURL: URL) throws -> PluginPackageInspection {
        let isDirectory = try checkSourceExistsAndNotSymlink(at: sourceURL)
        if isDirectory {
            let manifest = try validateDirectoryTree(at: sourceURL)
            let iconData = manifest.icon.flatMap { try? Data(contentsOf: sourceURL.appendingPathComponent($0)) }
            return makeInspection(manifest: manifest, sourceURL: sourceURL, isArchive: false, iconData: iconData)
        } else {
            let stagingRoot = try makeStagingDirectory(under: fileManager.temporaryDirectory)
            defer { try? fileManager.removeItem(at: stagingRoot) }

            let extractedRoot = try extractAndValidateArchive(at: sourceURL, into: stagingRoot)
            let manifest = try validateDirectoryTree(at: extractedRoot)
            let iconData = manifest.icon.flatMap { try? Data(contentsOf: extractedRoot.appendingPathComponent($0)) }
            return makeInspection(manifest: manifest, sourceURL: sourceURL, isArchive: true, iconData: iconData)
        }
    }

    /// Transactionally installs or updates a `.edictplugin` ZIP archive into `Plugins/<plugin-id>/`.
    /// Any validation or extraction error rolls back cleanly without affecting an existing installation.
    func installArchive(at archiveURL: URL) throws -> (manifest: PluginManifest, destinationURL: URL) {
        let (manifest, transaction) = try installArchiveWithTransaction(at: archiveURL)
        transaction.commit()
        return (manifest, transaction.destinationURL)
    }

    /// Transactionally validates and copies a plain plugin folder into `Plugins/<plugin-id>/`.
    /// Deleting or moving the original external folder afterward does not affect the installed plugin.
    func installFolder(from folderURL: URL) throws -> (manifest: PluginManifest, destinationURL: URL) {
        let (manifest, transaction) = try installFolderWithTransaction(from: folderURL)
        transaction.commit()
        return (manifest, transaction.destinationURL)
    }

    /// Validates a local development folder in-place without copying it into `Plugins/`.
    /// Rejects symlinks, invalid manifests, missing entry scripts, oversized trees, and bad icons.
    func validateDevelopmentFolder(at folderURL: URL) throws -> PluginManifest {
        let isDirectory = try checkSourceExistsAndNotSymlink(at: folderURL)
        guard isDirectory else {
            throw PluginInstallError.sourceNotFound("Development folder is not a directory: \(folderURL.path)")
        }
        return try validateDirectoryTree(at: folderURL)
    }

    /// Removes the installed plugin package directory `Plugins/<plugin-id>/` if present.
    func removeInstalledPackage(pluginID: String) throws {
        let destinationURL = pathManager.pluginDirectory(for: pluginID)
        guard fileManager.fileExists(atPath: destinationURL.path) else { return }
        do {
            try fileManager.removeItem(at: destinationURL)
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }
    }

    /// Installs or updates a `.edictplugin` archive while keeping a temporary backup of the prior
    /// package until the caller commits (after registry persistence succeeds) or rolls back.
    func installArchiveWithTransaction(
        at archiveURL: URL
    ) throws
        -> (manifest: PluginManifest, transaction: PluginPackageSwapTransaction) {
        let isDirectory = try checkSourceExistsAndNotSymlink(at: archiveURL)
        guard !isDirectory else {
            throw PluginInstallError.invalidArchive("Expected a .edictplugin archive file, not a directory.")
        }

        try pathManager.ensureDirectoryExists(at: pathManager.pluginsDirectory)
        // Stage inside `Plugins/` so directory moves stay on the same filesystem volume.
        let stagingRoot = try makeStagingDirectory(under: pathManager.pluginsDirectory)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        let extractedRoot = try extractAndValidateArchive(at: archiveURL, into: stagingRoot)
        let manifest = try validateDirectoryTree(at: extractedRoot)
        let destinationURL = pathManager.pluginDirectory(for: manifest.id)

        let transaction = try atomicallySwapDirectory(from: extractedRoot, to: destinationURL)
        return (manifest, transaction)
    }

    /// Copies a validated plain plugin folder into `Plugins/<plugin-id>/` while keeping a temporary
    /// backup of any prior package until the caller commits or rolls back.
    func installFolderWithTransaction(
        from folderURL: URL
    ) throws
        -> (manifest: PluginManifest, transaction: PluginPackageSwapTransaction) {
        let standardizedSource = folderURL.standardizedFileURL
        let isDirectory = try checkSourceExistsAndNotSymlink(at: standardizedSource)
        guard isDirectory else {
            throw PluginInstallError.sourceNotFound("Plugin folder is not a directory: \(folderURL.path)")
        }

        // Validate source tree upfront before copying into Plugins/.
        _ = try validateDirectoryTree(at: standardizedSource)

        try pathManager.ensureDirectoryExists(at: pathManager.pluginsDirectory)
        // Stage inside `Plugins/` so directory moves stay on the same filesystem volume.
        let stagingRoot = try makeStagingDirectory(under: pathManager.pluginsDirectory)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        let packageRoot = stagingRoot.appendingPathComponent("package", isDirectory: true)
        try copyDirectoryTreeSafely(from: standardizedSource, to: packageRoot, relativePrefix: "")

        // Re-validate the copied staging tree to guard against TOCTOU mutations during copy.
        let manifest = try validateDirectoryTree(at: packageRoot)
        let destinationURL = pathManager.pluginDirectory(for: manifest.id)

        let transaction = try atomicallySwapDirectory(from: packageRoot, to: destinationURL)
        return (manifest, transaction)
    }

    /// Pre-extraction ZIP validation checking archive size, entry count, zip bombs,
    /// path traversal, encrypted entries, and UNIX symlinks in the Central Directory.
    func validateZipArchive(at archiveURL: URL) throws {
        let attrs = try fileManager.attributesOfItem(atPath: archiveURL.path)
        let archiveBytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard archiveBytes > 0 else {
            throw PluginInstallError.invalidArchive("Archive file is empty.")
        }
        guard archiveBytes <= limits.maxArchiveBytes else {
            throw PluginInstallError.archiveTooLarge(bytes: archiveBytes, limit: limits.maxArchiveBytes)
        }

        let archiveData: Data
        do {
            archiveData = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        } catch {
            throw PluginInstallError.invalidArchive(error.localizedDescription)
        }
        try inspectZipCentralDirectory(data: archiveData)
    }

    // MARK: Private

    private let pathManager: AppPathManager
    private let fileManager: FileManager
    private let limits: PluginInstallLimits

    private func makeInspection(
        manifest: PluginManifest,
        sourceURL: URL,
        isArchive: Bool,
        iconData: Data?
    )
        -> PluginPackageInspection {
        PluginPackageInspection(
            manifest: manifest,
            sourceURL: sourceURL,
            isArchive: isArchive,
            iconData: iconData,
            requestedNetworkScopes: manifest.requestedNetworkScopes,
            requiresLoopbackOrIntranetWarning: manifest.requiresLoopbackOrIntranetPermission,
            requiresDirectSecretReadWarning: manifest.requiresDirectSecretRead
        )
    }

    private func checkSourceExistsAndNotSymlink(at url: URL) throws -> Bool {
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            throw PluginInstallError.sourceNotFound(url.path)
        }
        guard let fileType = attrs[.type] as? FileAttributeType else {
            throw PluginInstallError.sourceNotFound(url.path)
        }
        if fileType == .typeSymbolicLink {
            throw PluginInstallError.symlinkNotAllowed(url.lastPathComponent)
        }
        return fileType == .typeDirectory
    }

    private func makeStagingDirectory(under parent: URL) throws -> URL {
        let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            return staging
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }
    }

    private func extractAndValidateArchive(at archiveURL: URL, into stagingRoot: URL) throws -> URL {
        // Parse the ZIP Central Directory BEFORE extracting a single byte to block
        // path traversal, symlinks, encrypted archives, and zip bombs upfront.
        try validateZipArchive(at: archiveURL)

        let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        do {
            try fileManager.createDirectory(at: extractDir, withIntermediateDirectories: true)
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }

        var unzipError: NSError?
        let unzipped = SSZipArchive.unzipFile(
            atPath: archiveURL.path,
            toDestination: extractDir.path,
            preserveAttributes: false,
            overwrite: true,
            nestedZipLevel: 0,
            password: nil,
            error: &unzipError,
            delegate: nil,
            progressHandler: nil,
            completionHandler: nil
        )
        guard unzipped else {
            throw PluginInstallError.invalidArchive(unzipError?.localizedDescription ?? "Failed to unzip archive.")
        }

        // Remove macOS Finder metadata directory if present.
        let macosxDir = extractDir.appendingPathComponent("__MACOSX", isDirectory: true)
        if fileManager.fileExists(atPath: macosxDir.path) {
            try? fileManager.removeItem(at: macosxDir)
        }

        return try resolvePackageRoot(in: extractDir)
    }

    private func resolvePackageRoot(in extractDir: URL) throws -> URL {
        let directManifest = extractDir.appendingPathComponent("manifest.json", isDirectory: false)
        if fileManager.fileExists(atPath: directManifest.path) {
            return extractDir
        }

        // Support single top-level wrapper folder (standard macOS Compress behavior).
        let children = (try? fileManager.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: nil,
            options: []
        )) ?? []
        let meaningfulChildren = children
            .filter { $0.lastPathComponent != ".DS_Store" && $0.lastPathComponent != "__MACOSX" }
        if meaningfulChildren.count == 1, let single = meaningfulChildren.first {
            let isDir = try checkSourceExistsAndNotSymlink(at: single)
            if isDir, fileManager.fileExists(atPath: single.appendingPathComponent("manifest.json").path) {
                return single
            }
        }

        throw PluginInstallError.missingManifest
    }

    private func validateDirectoryTree(at rootURL: URL) throws -> PluginManifest {
        let standardizedRoot = rootURL.standardizedFileURL
        var totalBytes = 0
        var entryCount = 0

        try scanTree(at: standardizedRoot, relativePrefix: "", totalBytes: &totalBytes, entryCount: &entryCount)

        let manifestURL = standardizedRoot.appendingPathComponent("manifest.json", isDirectory: false)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw PluginInstallError.missingManifest
        }

        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            throw PluginInstallError.invalidManifest("Unable to read manifest.json: \(error.localizedDescription)")
        }

        let manifest: PluginManifest
        do {
            manifest = try PluginManifestValidator.decodeAndValidate(from: manifestData)
        } catch {
            throw PluginInstallError.invalidManifest(error.localizedDescription)
        }

        // Validate `main` script exists inside package root, is regular, non-empty, and UTF-8 readable.
        let mainURL = try resolveSafeChild(relativePath: manifest.main, under: standardizedRoot)
        let mainAttrs = try? fileManager.attributesOfItem(atPath: mainURL.path)
        guard (mainAttrs?[.type] as? FileAttributeType) == .typeRegular else {
            throw PluginInstallError.missingEntryScript(manifest.main)
        }
        let mainSize = (mainAttrs?[.size] as? NSNumber)?.intValue ?? 0
        guard mainSize > 0, mainSize <= limits.maxSingleFileBytes else {
            throw PluginInstallError.fileTooLarge(
                path: manifest.main,
                bytes: mainSize,
                limit: limits.maxSingleFileBytes
            )
        }
        guard let mainData = try? Data(contentsOf: mainURL),
              String(data: mainData, encoding: .utf8) != nil
        else {
            throw PluginInstallError.invalidEntryScript("Entry script '\(manifest.main)' must be valid UTF-8.")
        }

        // Validate optional `icon` PNG if declared.
        if let iconPath = manifest.icon {
            let iconURL = try resolveSafeChild(relativePath: iconPath, under: standardizedRoot)
            do {
                _ = try PluginIconValidator.validatePNG(
                    at: iconURL,
                    maxBytes: limits.maxIconBytes,
                    maxPixelDimension: limits.maxIconPixelDimension
                )
            } catch {
                throw PluginInstallError.invalidIcon(error.localizedDescription)
            }
        }

        return manifest
    }

    private func scanTree(
        at dirURL: URL,
        relativePrefix: String,
        totalBytes: inout Int,
        entryCount: inout Int
    ) throws {
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }

        for child in children {
            let name = child.lastPathComponent
            if name == ".DS_Store" || name == "__MACOSX" {
                continue
            }
            let relativePath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            entryCount += 1
            if entryCount > limits.maxEntryCount {
                throw PluginInstallError.tooManyEntries(count: entryCount, limit: limits.maxEntryCount)
            }

            let attrs: [FileAttributeKey: Any]
            do {
                attrs = try fileManager.attributesOfItem(atPath: child.path)
            } catch {
                throw PluginInstallError.fileSystemError(error.localizedDescription)
            }

            switch attrs[.type] as? FileAttributeType {
            case .typeSymbolicLink:
                throw PluginInstallError.symlinkNotAllowed(relativePath)
            case .typeDirectory:
                try scanTree(at: child, relativePrefix: relativePath, totalBytes: &totalBytes, entryCount: &entryCount)
            case .typeRegular:
                let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if fileSize > limits.maxSingleFileBytes {
                    throw PluginInstallError.fileTooLarge(
                        path: relativePath,
                        bytes: fileSize,
                        limit: limits.maxSingleFileBytes
                    )
                }
                totalBytes += fileSize
                if totalBytes > limits.maxExtractedTotalBytes {
                    throw PluginInstallError.archiveTooLarge(bytes: totalBytes, limit: limits.maxExtractedTotalBytes)
                }
            default:
                throw PluginInstallError.unsafeArchiveEntry(relativePath)
            }
        }
    }

    private func resolveSafeChild(relativePath: String, under rootURL: URL) throws -> URL {
        let candidate = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw PluginInstallError.unsafeArchiveEntry(relativePath)
        }
        return candidate
    }

    private func copyDirectoryTreeSafely(
        from sourceDir: URL,
        to destinationDir: URL,
        relativePrefix: String
    ) throws {
        do {
            try fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }

        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: sourceDir,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }

        for child in children {
            let name = child.lastPathComponent
            if name == ".DS_Store" || name == "__MACOSX" {
                continue
            }
            let relativePath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            let attrs: [FileAttributeKey: Any]
            do {
                attrs = try fileManager.attributesOfItem(atPath: child.path)
            } catch {
                throw PluginInstallError.fileSystemError(error.localizedDescription)
            }

            let destinationChild = destinationDir.appendingPathComponent(name)
            switch attrs[.type] as? FileAttributeType {
            case .typeSymbolicLink:
                throw PluginInstallError.symlinkNotAllowed(relativePath)
            case .typeDirectory:
                try copyDirectoryTreeSafely(
                    from: child,
                    to: destinationChild,
                    relativePrefix: relativePath
                )
            case .typeRegular:
                do {
                    try fileManager.copyItem(at: child, to: destinationChild)
                } catch {
                    throw PluginInstallError.fileSystemError(error.localizedDescription)
                }
            default:
                throw PluginInstallError.unsafeArchiveEntry(relativePath)
            }
        }
    }

    private func atomicallySwapDirectory(
        from stagedRoot: URL,
        to destinationURL: URL
    ) throws
        -> PluginPackageSwapTransaction {
        do {
            if fileManager.fileExists(atPath: destinationURL.path) {
                let backupName = ".backup-\(destinationURL.lastPathComponent)-\(UUID().uuidString)"
                let backupURL = destinationURL
                    .deletingLastPathComponent()
                    .appendingPathComponent(backupName, isDirectory: true)
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: stagedRoot,
                    backupItemName: backupName,
                    options: [.withoutDeletingBackupItem]
                )
                return PluginPackageSwapTransaction(
                    destinationURL: destinationURL,
                    backupURL: backupURL,
                    fileManager: fileManager
                )
            } else {
                try fileManager.moveItem(at: stagedRoot, to: destinationURL)
                return PluginPackageSwapTransaction(
                    destinationURL: destinationURL,
                    backupURL: nil,
                    fileManager: fileManager
                )
            }
        } catch {
            throw PluginInstallError.fileSystemError(error.localizedDescription)
        }
    }
}

// MARK: - PluginPackageSwapTransaction

/// Tracks a staged directory swap so the caller can commit (remove backup) after registry
/// persistence succeeds or roll back cleanly to the prior package on failure.
struct PluginPackageSwapTransaction {
    let destinationURL: URL
    let backupURL: URL?
    let fileManager: FileManager

    func commit() {
        guard let backupURL else { return }
        try? fileManager.removeItem(at: backupURL)
    }

    func rollback() throws {
        if let backupURL, fileManager.fileExists(atPath: backupURL.path) {
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: backupURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: backupURL, to: destinationURL)
            }
        } else if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
    }
}

// MARK: - ZIP Central Directory Safety Inspector

extension PluginInstaller {
    private static let eocdSignature: UInt32 = 0x0605_4B50
    private static let cdHeaderSignature: UInt32 = 0x0201_4B50
    private static let unixSymlinkModeMask: UInt32 = 0o170000
    private static let unixSymlinkModeValue: UInt32 = 0o120000

    /// Parses the ZIP End-of-Central-Directory and Central Directory headers to reject
    /// path traversal, symlinks, encrypted entries, and oversized payloads before extraction.
    private func inspectZipCentralDirectory(data: Data) throws {
        let count = data.count
        guard count >= 22 else {
            throw PluginInstallError.invalidArchive("File is too small to be a valid ZIP archive.")
        }

        // Locate EOCD record within the last 65,557 bytes (22-byte header + max 65,535-byte comment).
        let minOffset = max(0, count - 65_557)
        var eocdOffset: Int?
        var cursor = count - 22
        while cursor >= minOffset {
            if readUInt32LE(data, at: cursor) == Self.eocdSignature {
                eocdOffset = cursor
                break
            }
            cursor -= 1
        }

        guard let eocd = eocdOffset else {
            throw PluginInstallError.invalidArchive("Missing ZIP End of Central Directory record.")
        }

        let entryCount = Int(readUInt16LE(data, at: eocd + 10))
        let cdSize = Int(readUInt32LE(data, at: eocd + 12))
        let cdOffset = Int(readUInt32LE(data, at: eocd + 16))

        guard entryCount <= limits.maxEntryCount else {
            throw PluginInstallError.tooManyEntries(count: entryCount, limit: limits.maxEntryCount)
        }
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocd else {
            throw PluginInstallError.invalidArchive("Corrupt ZIP Central Directory bounds.")
        }

        var offset = cdOffset
        var totalUncompressedBytes = 0

        for _ in 0 ..< entryCount {
            guard offset + 46 <= cdOffset + cdSize,
                  readUInt32LE(data, at: offset) == Self.cdHeaderSignature
            else {
                throw PluginInstallError.invalidArchive("Corrupt ZIP Central Directory entry.")
            }

            let versionMadeBy = readUInt16LE(data, at: offset + 4)
            let generalPurposeFlags = readUInt16LE(data, at: offset + 8)
            let rawUncompressedSize = readUInt32LE(data, at: offset + 24)
            let nameLength = Int(readUInt16LE(data, at: offset + 28))
            let extraLength = Int(readUInt16LE(data, at: offset + 30))
            let commentLength = Int(readUInt16LE(data, at: offset + 32))
            let externalAttributes = readUInt32LE(data, at: offset + 38)

            let nameStart = offset + 46
            let nameEnd = nameStart + nameLength
            let extraEnd = nameEnd + extraLength
            guard extraEnd <= cdOffset + cdSize else {
                throw PluginInstallError.invalidArchive("Truncated ZIP entry metadata.")
            }

            let uncompressedSize = try resolveUncompressedSize(
                raw32: rawUncompressedSize,
                extraFieldData: data,
                extraStart: nameEnd,
                extraEnd: extraEnd
            )

            let nameData = data.subdata(in: nameStart ..< nameEnd)
            guard let entryName = String(data: nameData, encoding: .utf8) else {
                throw PluginInstallError.unsafeArchiveEntry("<non-utf8-entry>")
            }

            // Reject encrypted entries.
            if (generalPurposeFlags & 0x0001) != 0 {
                throw PluginInstallError.invalidArchive("Encrypted ZIP entries are not supported.")
            }

            // Reject path traversal, absolute paths, or Windows separators.
            try validateArchiveEntryName(entryName)

            // Reject UNIX symbolic links (host OS = UNIX (3) or macOS (19), mode S_IFLNK).
            let hostOS = versionMadeBy >> 8
            if hostOS == 3 || hostOS == 19 {
                let unixMode = (externalAttributes >> 16) & Self.unixSymlinkModeMask
                if unixMode == Self.unixSymlinkModeValue {
                    throw PluginInstallError.symlinkNotAllowed(entryName)
                }
            }

            if uncompressedSize > limits.maxSingleFileBytes {
                throw PluginInstallError.fileTooLarge(
                    path: entryName,
                    bytes: uncompressedSize,
                    limit: limits.maxSingleFileBytes
                )
            }
            totalUncompressedBytes += uncompressedSize
            if totalUncompressedBytes > limits.maxExtractedTotalBytes {
                throw PluginInstallError.archiveTooLarge(
                    bytes: totalUncompressedBytes,
                    limit: limits.maxExtractedTotalBytes
                )
            }

            offset = nameEnd + extraLength + commentLength
        }
    }

    private func validateArchiveEntryName(_ name: String) throws {
        if name.isEmpty || name.hasPrefix("/") || name.contains("\\") || name.contains("\0") {
            throw PluginInstallError.unsafeArchiveEntry(name)
        }
        let segments = name.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments where segment == ".." {
            throw PluginInstallError.unsafeArchiveEntry(name)
        }
    }

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(data, at: offset))
            | (UInt64(readUInt32LE(data, at: offset + 4)) << 32)
    }

    private func resolveUncompressedSize(
        raw32: UInt32,
        extraFieldData data: Data,
        extraStart: Int,
        extraEnd: Int
    ) throws
        -> Int {
        guard raw32 == 0xFFFF_FFFF else {
            return Int(raw32)
        }

        // Parse ZIP64 Extended Information Extra Field (header ID 0x0001).
        var cursor = extraStart
        while cursor + 4 <= extraEnd {
            let headerID = readUInt16LE(data, at: cursor)
            let fieldSize = Int(readUInt16LE(data, at: cursor + 2))
            let valueStart = cursor + 4
            let valueEnd = valueStart + fieldSize
            guard valueEnd <= extraEnd else { break }

            if headerID == 0x0001, fieldSize >= 8 {
                let size64 = readUInt64LE(data, at: valueStart)
                guard size64 <= UInt64(Int.max) else {
                    throw PluginInstallError.archiveTooLarge(bytes: Int.max, limit: limits.maxExtractedTotalBytes)
                }
                return Int(size64)
            }
            cursor = valueEnd
        }

        throw PluginInstallError.invalidArchive("ZIP64 entry is missing its 64-bit uncompressed size.")
    }
}
