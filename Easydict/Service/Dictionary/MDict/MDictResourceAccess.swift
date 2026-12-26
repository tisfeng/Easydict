//
//  MDictResourceAccess.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - MDictResourceAccess

/// Stored with one MDX record. Selecting a folder includes its supported assets recursively.
struct MDictResourceAccess: Codable, Hashable, Sendable {
    // MARK: Lifecycle

    init?(mdxURL: URL, selection: [URL]) {
        guard let identity = Identity(mdxURL), !selection.isEmpty,
              let root = Self.rootPath(for: mdxURL) else { return nil }
        self.identity = identity
        for url in selection {
            let keys: Set<URLResourceKey> = [.canonicalPathKey, .isDirectoryKey, .isRegularFileKey]
            guard let values = try? url.resourceValues(forKeys: keys), let path = values.canonicalPath,
                  path == root || path.hasPrefix(root + "/")
            else { return nil }

            if values.isDirectory == true {
                directories.insert(path)
            } else if values.isRegularFile == true, MDictResources.extensions.contains(url.pathExtension.lowercased()) {
                files.insert(path)
            } else {
                return nil
            }
        }
    }

    // MARK: Internal

    var paths: [String] { files.union(directories).sorted() }

    // canonicalPath also expands system aliases such as /var before the no-follow open.
    static func rootPath(for mdxURL: URL) -> String? {
        try? mdxURL.deletingLastPathComponent().resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
    }

    func allows(_ path: String) -> Bool {
        files.contains(path) || directories.contains { path.hasPrefix($0 + "/") }
    }

    func matchesIgnoringCase(_ path: String) -> Bool {
        files.contains { path.caseInsensitiveCompare($0) == .orderedSame }
            || directories.contains { path.range(of: $0 + "/", options: [.anchored, .caseInsensitive]) != nil }
    }

    func applies(to url: URL) -> Bool {
        guard let identity else { return false }
        return identity == Identity(url)
    }

    /// Explicit confirmation is required to transfer a grant to a replaced MDX.
    func renewed(for url: URL) -> Self? {
        guard let identity = Identity(url) else { return nil }
        var copy = self
        copy.identity = identity
        return copy
    }

    // MARK: Private

    private struct Identity: Codable, Hashable, Sendable {
        // MARK: Lifecycle

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.device = info.st_dev
            self.inode = info.st_ino
            self.size = info.st_size
            self.modified = info.st_mtimespec.tv_sec
            self.nanoseconds = info.st_mtimespec.tv_nsec
        }

        // MARK: Internal

        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Int
        let nanoseconds: Int
    }

    private var identity: Identity?

    private var files = Set<String>()
    private var directories = Set<String>()
}
