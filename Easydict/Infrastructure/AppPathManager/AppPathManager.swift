//
//  AppPathManager.swift
//  Easydict
//
//  Created by Alfred on 2026/09/14.
//

import Foundation

// MARK: - AppPathManager

/// Provides the app-scoped filesystem locations used by Easydict.
///
/// Path lookup is side-effect free. Call `ensureDirectoryExists(at:attributes:)`
/// explicitly before writing to a directory.
final class AppPathManager {
    // MARK: Lifecycle

    init(
        bundleIdentifier: String,
        applicationSupportBaseURL: URL,
        cachesBaseURL: URL
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.applicationSupportBaseURL = applicationSupportBaseURL
        self.cachesBaseURL = cachesBaseURL
    }

    // MARK: Internal

    static let current = AppPathManager(
        bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.izual.Easydict",
        applicationSupportBaseURL: FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].resolvingSymlinksInPath(),
        cachesBaseURL: FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        )[0]
    )

    let bundleIdentifier: String

    /// The bundle-scoped root in `Application Support`.
    var appSupportDirectory: URL {
        applicationSupportBaseURL.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    /// The bundle-scoped root in `Caches`.
    var cachesDirectory: URL {
        cachesBaseURL.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    /// An empty preference follows the current app's storage location.
    func vocabularyDirectory(customPath: String) -> URL {
        customPath.isEmpty
            ? appSupportDirectory.appendingPathComponent("Vocabulary", isDirectory: true)
            : URL(fileURLWithPath: customPath, isDirectory: true)
    }

    /// Creates a directory and any missing ancestors.
    func ensureDirectoryExists(
        at directoryURL: URL,
        attributes: [FileAttributeKey: Any]? = nil
    ) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: attributes
        )
    }

    // MARK: Private

    private let applicationSupportBaseURL: URL
    private let cachesBaseURL: URL
}

// MARK: - Cache

extension AppPathManager {
    /// The root directory for app-managed disposable data.
    var cacheDirectory: URL {
        appSupportDirectory.appendingPathComponent("cache", isDirectory: true)
    }

    /// The directory containing downloaded pronunciation audio.
    var audioCacheDirectory: URL {
        cacheDirectory.appendingPathComponent("audio", isDirectory: true)
    }

    var mdictMetadataCacheDirectory: URL {
        cacheDirectory.appendingPathComponent("mdict-metadata", isDirectory: true)
    }

    func cliModelCatalogURL(for providerID: String) -> URL {
        cacheDirectory.appendingPathComponent(providerID, isDirectory: true)
            .appendingPathComponent("models.json")
    }

    /// The previous downloaded pronunciation audio location.
    var legacyAudioCacheDirectory: URL {
        cachesDirectory.appendingPathComponent("audio", isDirectory: true)
    }

    /// The previous MDict metadata cache location.
    var legacyMDictMetadataCacheDirectory: URL {
        appSupportDirectory.appendingPathComponent("mdict-metadata-cache", isDirectory: true)
    }
}

// MARK: - Logs

extension AppPathManager {
    /// The root directory for all Easydict-managed logs.
    var logsDirectory: URL {
        appSupportDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    /// The root directory for app, crash, and OCR diagnostic logs.
    var appLogDirectory: URL {
        logsDirectory.appendingPathComponent("app", isDirectory: true)
    }

    /// The default application log directory.
    var defaultLogDirectory: URL {
        appLogDirectory.appendingPathComponent("Default", isDirectory: true)
    }

    /// The directory for archived app crash and diagnostic reports.
    var crashLogDirectory: URL {
        appLogDirectory.appendingPathComponent("Crash", isDirectory: true)
    }

    var ocrImageDirectory: URL {
        appLogDirectory.appendingPathComponent("Image", isDirectory: true)
    }

    var ocrCroppedImageFileURL: URL {
        ocrImageDirectory.appendingPathComponent("ocr_cropped_image.png", isDirectory: false)
    }

    var claudeCodeLogDirectory: URL {
        logsDirectory.appendingPathComponent("claude-code", isDirectory: true)
    }

    var githubCopilotLogDirectory: URL {
        logsDirectory.appendingPathComponent("github-copilot", isDirectory: true)
    }

    var antigravityCLILogDirectory: URL {
        logsDirectory.appendingPathComponent("antigravity-cli", isDirectory: true)
    }

    /// The previous CocoaLumberjack-compatible log root.
    var legacyAppLogDirectory: URL {
        cachesDirectory.appendingPathComponent("MMLogs", isDirectory: true)
    }
}
