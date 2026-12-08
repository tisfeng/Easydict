//
//  CLIExecutableLocator.swift
//  Easydict
//

import Foundation

// MARK: - CLIExecutableLocator

/// Locates and caches a local CLI executable via the user's login shell and fallback paths.
///
/// The cached path is revalidated on each lookup so an uninstall or upgrade is detected
/// automatically, while holding a lock during slow-path discovery prevents concurrent
/// first-time callers from spawning redundant login shells.
final class CLIExecutableLocator: @unchecked Sendable {
    // MARK: Lifecycle

    init(
        binaryName: String,
        fallbackPaths: [String],
        runLoginShell: @escaping @Sendable (String) -> String? = { CLIEnvironment.runViaLoginShell($0) },
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.binaryName = binaryName
        self.fallbackPaths = fallbackPaths
        self.runLoginShell = runLoginShell
        self.isExecutable = isExecutable
    }

    // MARK: Internal

    /// Returns the detected executable path, or `nil` if the binary cannot be found.
    func detectPath() -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = cachedPath {
            if isExecutable(cached) {
                return cached
            }
            cachedPath = nil
        }

        var resolvedPath: String?

        // Login shell scripts can emit banners before `which` output, so inspect each line
        // and accept only the first executable matching the expected basename.
        if let raw = runLoginShell("which \(binaryName)") {
            resolvedPath = raw
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first {
                    !$0.isEmpty
                        && URL(fileURLWithPath: $0).lastPathComponent == binaryName
                        && isExecutable($0)
                }
        }

        if resolvedPath == nil {
            for candidate in fallbackPaths where isExecutable(candidate) {
                resolvedPath = candidate
                break
            }
        }

        if let path = resolvedPath {
            cachedPath = path
            return path
        }
        return nil
    }

    /// Clears the cached executable path.
    func clearCache() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cachedPath = nil
    }

    // MARK: Private

    private let binaryName: String
    private let fallbackPaths: [String]
    private let runLoginShell: @Sendable (String) -> String?
    private let isExecutable: @Sendable (String) -> Bool
    private let cacheLock = NSLock()
    private var cachedPath: String?
}
