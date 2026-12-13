//
//  MDictResources.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - MDictResourceAccess

/// Stored with one MDX record. Selecting a folder includes its supported assets recursively.
struct MDictResourceAccess: Codable, Hashable, Sendable {
    // MARK: Lifecycle

    init?(mdxURL: URL, selection: [URL]) {
        guard !selection.isEmpty, let root = Self.rootPath(for: mdxURL) else { return nil }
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

    // MARK: Fileprivate

    // canonicalPath also expands system aliases such as /var before the no-follow open.
    fileprivate static func rootPath(for mdxURL: URL) -> String? {
        try? mdxURL.deletingLastPathComponent().resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
    }

    fileprivate func allows(_ path: String) -> Bool {
        files.contains(path) || directories.contains { path.hasPrefix($0 + "/") }
    }

    fileprivate func matchesIgnoringCase(_ path: String) -> Bool {
        files.contains { path.caseInsensitiveCompare($0) == .orderedSame }
            || directories.contains { path.range(of: $0 + "/", options: [.anchored, .caseInsensitive]) != nil }
    }

    // MARK: Private

    private var files = Set<String>()
    private var directories = Set<String>()
}

// MARK: - MDictResourceBudget

/// Every occurrence consumes space in the output, including cache hits and CSS URLs.
struct MDictResourceBudget {
    // MARK: Fileprivate

    fileprivate mutating func reserve(_ bytes: Int, for mime: String) -> Bool {
        switch mime.prefix(while: { $0 != "/" }) {
        case "image": return images.reserve(bytes)
        case "audio", "video": return media.reserve(bytes)
        case "font": return fonts.reserve(bytes)
        default: return other.reserve(bytes)
        }
    }

    // MARK: Private

    private struct Allowance {
        var bytes: Int
        var count = 96

        mutating func reserve(_ size: Int) -> Bool {
            guard count > 0, bytes >= size else { return false }
            count -= 1
            bytes -= size
            return true
        }
    }

    private var images = Allowance(bytes: 1536 * 1024)
    private var media = Allowance(bytes: 2048 * 1024)
    private var fonts = Allowance(bytes: 1536 * 1024)
    private var other = Allowance(bytes: 512 * 1024)
}

// MARK: - ResourcePath

/// Keep the exact archive spelling separate from the normalized, MDX-relative file path.
private struct ResourcePath: Hashable {
    // MARK: Lifecycle

    init?(_ key: String, relativeTo directory: String? = nil) {
        let path = String(key.prefix { $0 != "?" && $0 != "#" })
        let decoded = path.removingPercentEncoding ?? path
        guard !decoded.isEmpty, !decoded.contains("\0"), !decoded.contains(":") else { return nil }

        let rooted = decoded.hasPrefix("/") || decoded.hasPrefix("\\")
        let base = rooted ? nil : directory
        let qualified = base.map { $0 + "/" + decoded } ?? decoded
        var segments: [Substring] = []
        for part in qualified.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            if part == "." { continue }
            if part == ".." {
                guard !segments.isEmpty else { return nil }
                segments.removeLast()
            } else {
                segments.append(part)
            }
        }
        guard !segments.isEmpty else { return nil }
        self.exact = qualified
        self.normalized = segments.joined(separator: "/")
        self.isRooted = rooted
        // Some MDDs flatten a stylesheet's sibling assets into the archive root.
        self.flatName = base != nil && !decoded.contains("/") && !decoded.contains("\\") ? decoded : nil
    }

    // MARK: Internal

    let normalized: String
    let isRooted: Bool

    var fileExtension: String { (normalized as NSString).pathExtension.lowercased() }
    var directory: String? {
        guard let slash = normalized.lastIndex(of: "/") else { return nil }
        return String(normalized[..<slash])
    }

    var archiveKeys: [String] {
        let windows = normalized.replacingOccurrences(of: "/", with: "\\")
        var keys = [exact, normalized, windows, "\\" + windows, "/" + normalized]
        if let flatName {
            keys += [flatName, "\\" + flatName, "/" + flatName]
        }
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    // MARK: Private

    private let exact: String
    private let flatName: String?
}

// MARK: - ResourceCache

/// Bounded LRU shared by the different kinds of immutable dictionary resources.
private struct ResourceCache<Value> {
    // MARK: Lifecycle

    init(limit: Int) {
        self.limit = limit
    }

    // MARK: Internal

    mutating func value(for key: ResourcePath) -> Value? {
        guard let entry = entries[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return entry.value
    }

    mutating func insert(_ value: Value, for key: ResourcePath, cost: Int) {
        guard cost <= limit, entries[key] == nil else { return }
        entries[key] = (value, cost)
        order.append(key)
        total += cost
        while total > limit, let oldest = order.first {
            order.removeFirst()
            total -= entries.removeValue(forKey: oldest)?.cost ?? 0
        }
    }

    // MARK: Private

    private let limit: Int
    private var entries: [ResourcePath: (value: Value, cost: Int)] = [:]
    private var order: [ResourcePath] = []
    private var total = 0
}

// MARK: - MDictResources

/// Dictionary-scoped readers and caches. All calls are serialized by MDictDictionary.lookupLock.
final class MDictResources {
    // MARK: Lifecycle

    init(mdxURL: URL, mddURLs: [URL], encoding: String.Encoding, access: MDictResourceAccess?) {
        self.root = MDictResourceAccess.rootPath(for: mdxURL)
        self.baseCSS = mdxURL.deletingPathExtension().appendingPathExtension("css").lastPathComponent
        self.mddURLs = mddURLs
        self.encoding = encoding
        self.access = access
    }

    // MARK: Internal

    struct Stylesheet {
        let text: String
        let directory: String?
        let isBaseFile: Bool
    }

    static let extensions = Set(mimeTypes.keys).union(["css", "js"])

    /// The traditional same-name stylesheet is independent of any archive entry with the same key.
    private(set) lazy var baseStylesheet: String? = {
        guard let data = readFile(baseCSS) else { return nil }
        return decode((data, true))
    }()

    func lookupResource(_ key: String) throws -> Data? {
        guard let path = ResourcePath(key) else { return nil }
        return try archiveData(for: path)
    }

    func dataURI(for key: String, relativeTo directory: String?, budget: inout MDictResourceBudget) -> String? {
        guard let path = ResourcePath(key, relativeTo: directory) else { return nil }
        let mime = Self.mimeTypes[path.fileExtension] ?? "application/octet-stream"
        if let cached = dataURIs.value(for: path) {
            return budget.reserve(cached.utf8.count, for: mime) ? cached : nil
        }
        guard let data = resource(for: path)?.data else { return nil }
        let prefix = "data:\(mime);base64,"
        let size = prefix.utf8.count + (data.count + 2) / 3 * 4
        guard budget.reserve(size, for: mime) else { return nil }
        let result = prefix + data.base64EncodedString()
        dataURIs.insert(result, for: path, cost: size)
        return result
    }

    func scriptText(for key: String) -> String? {
        guard let path = ResourcePath(key),
              let resource = resource(for: path, textExtension: "js")
        else { return nil }
        return decode(resource)
    }

    func stylesheet(for key: String) -> Stylesheet? {
        guard let path = ResourcePath(key) else { return nil }
        if let cached = stylesheets.value(for: path) { return cached }
        guard let source = resource(for: path, textExtension: "css"), let text = decode(source) else { return nil }
        let sheet = Stylesheet(
            text: text,
            directory: path.directory,
            isBaseFile: source.isFile && path.normalized == baseCSS
        )
        // Cache source text only. Resolving URLs here would bake one entry's budget into the next.
        if text.utf8.count <= 2 * 1024 * 1024 {
            stylesheets.insert(sheet, for: path, cost: text.utf8.count)
        }
        return sheet
    }

    // MARK: Private

    private typealias Source = (data: Data, isFile: Bool)

    private static let mimeTypes = [
        "apng": "image/apng", "avif": "image/avif", "bmp": "image/bmp", "gif": "image/gif",
        "ico": "image/x-icon", "jpeg": "image/jpeg", "jpg": "image/jpeg", "png": "image/png",
        "svg": "image/svg+xml", "webp": "image/webp", "aac": "audio/aac", "m4a": "audio/mp4",
        "mp3": "audio/mpeg", "oga": "audio/ogg", "ogg": "audio/ogg", "wav": "audio/wav",
        "m4v": "video/mp4", "mov": "video/quicktime", "mp4": "video/mp4", "ogv": "video/ogg",
        "webm": "video/webm", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
    ]

    private let root: String?
    private let baseCSS: String
    private let mddURLs: [URL]
    private let encoding: String.Encoding
    private let access: MDictResourceAccess?
    private var dataURIs = ResourceCache<String>(limit: 32 * 1024 * 1024)
    private var stylesheets = ResourceCache<Stylesheet>(limit: 4 * 1024 * 1024)
    private var missing = ResourceCache<Bool>(limit: 512)

    private lazy var readers: [MDictReader] = mddURLs.compactMap { url in
        do {
            return try MDictReader(url: url)
        } catch {
            logError("MDictDictionary: failed to load MDD \(url.path): \(error)")
            return nil
        }
    }

    private func archiveData(for path: ResourcePath) throws -> Data? {
        let keys = path.archiveKeys
        for reader in readers {
            for key in keys {
                if let data = try reader.lookupData(for: key), !data.isEmpty { return data }
            }
        }
        return nil
    }

    private func resource(for path: ResourcePath, textExtension: String? = nil) -> Source? {
        guard missing.value(for: path) == nil else { return nil }
        if let data = try? archiveData(for: path) { return (data, false) }
        // A media reference (e.g. @import url(...)) cannot read a script or stylesheet.
        let ext = path.fileExtension
        guard !path.isRooted, textExtension.map({ ext == $0 }) ?? (Self.mimeTypes[ext] != nil) else { return nil }
        if let data = readFile(path.normalized) { return (data, true) }
        missing.insert(true, for: path, cost: 1)
        return nil
    }

    private func readFile(_ relativePath: String) -> Data? {
        guard let root else { return nil }
        let path = root + "/" + relativePath
        let needsVerification = relativePath != baseCSS && access?.allows(path) != true
        if needsVerification, access?.matchesIgnoringCase(path) != true { return nil }
        // Validate and read the same descriptor. Reject symlinks in every path component.
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // A case variant may name a different file on a case-sensitive volume.
        if needsVerification {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0,
                  access?.allows(String(cString: buffer)) == true else { return nil }
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 8 * 1024 * 1024
        else { return nil }
        return try? handle.read(upToCount: Int(info.st_size))
    }

    private func decode(_ source: Source) -> String? {
        // Standalone CSS and JS commonly use UTF-8 even when the MDX is UTF-16 or GB18030.
        let data = source.data
        if source.isFile {
            if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
                return String(data: data, encoding: .utf16)
            }
            if !data.contains(0), let text = String(data: data, encoding: .utf8) {
                return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
            }
        }
        return MDictDictionary.decodeResourceText(data, preferredEncoding: encoding)
    }
}
