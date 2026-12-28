//
//  MDictResources.swift
//  Easydict
//
//  Created by flyisland on 2026/12/13.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - MDictResourceBudget

/// Every occurrence consumes space in the output, including cache hits and CSS URLs.
struct MDictResourceBudget {
    // MARK: Lifecycle

    init(limit: Int) {
        self.remaining = max(0, limit)
    }

    // MARK: Internal

    var textLimit: Int { min(remaining, textRemaining) }

    mutating func reserveText(_ text: String) -> Bool {
        let bytes = text.utf8.count
        guard bytes <= textLimit else { return false }
        textRemaining -= bytes
        remaining -= bytes
        return true
    }

    // MARK: Fileprivate

    fileprivate func rawLimit(for mime: String, prefix: Int) -> Int {
        let pool = self[keyPath: pool(for: mime)]
        return pool.remainingItems > 0 ? max(0, min(remaining, pool.bytes) - prefix) / 4 * 3 : 0
    }

    fileprivate mutating func reserve(_ bytes: Int, for mime: String) -> Bool {
        guard remaining >= bytes, self[keyPath: pool(for: mime)].reserve(bytes) else { return false }
        remaining -= bytes
        return true
    }

    // MARK: Private

    private struct Allowance {
        var bytes: Int
        var remainingItems = 96

        mutating func reserve(_ size: Int) -> Bool {
            guard remainingItems > 0, bytes >= size else { return false }
            remainingItems -= 1
            bytes -= size
            return true
        }
    }

    private var remaining: Int
    private var textRemaining = 8 * 1024 * 1024
    private var images = Allowance(bytes: 1536 * 1024)
    private var media = Allowance(bytes: 2048 * 1024)
    private var fonts = Allowance(bytes: 1536 * 1024)
    private var other = Allowance(bytes: 512 * 1024)

    private func pool(for mime: String) -> WritableKeyPath<Self, Allowance> {
        switch mime.prefix(while: { $0 != "/" }) {
        case "image": return \.images
        case "audio", "video": return \.media
        case "font": return \.fonts
        default: return \.other
        }
    }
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
        // Root fallbacks apply only to archives, never to external file access.
        self.rootKeys = base == nil ? [] : ResourcePath(path)?.archiveKeys ?? []
    }

    // MARK: Internal

    let normalized: String
    let isRooted: Bool
    let rootKeys: [String]

    var fileExtension: String { (normalized as NSString).pathExtension.lowercased() }
    var directory: String? {
        guard let slash = normalized.lastIndex(of: "/") else { return nil }
        return String(normalized[..<slash])
    }

    var archiveKeys: [String] {
        let windows = normalized.replacingOccurrences(of: "/", with: "\\")
        let keys = [exact, normalized, windows, "\\" + windows, "/" + normalized]
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    // MARK: Private

    private let exact: String
}

// MARK: - ResourceCache

/// Bounded LRU shared by the different kinds of immutable dictionary resources.
private struct ResourceCache<Value> {
    // MARK: Lifecycle

    init(limit: Int) {
        self.limit = limit
    }

    // MARK: Internal

    // A budget rejection must not promote an unused entry.
    subscript(key: ResourcePath) -> Value? { entries[key]?.value }

    mutating func touch(_ key: ResourcePath) {
        order.removeAll { $0 == key }
        order.append(key)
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
        self.access = access?.applies(to: mdxURL) == true ? access : nil
    }

    // MARK: Internal

    struct Stylesheet {
        let text: String
        let directory: String?
        let isBaseFile: Bool
        let sourceBytes: Int
    }

    static let extensions = Set(mimeTypes.keys).union(["css", "js"])

    /// The traditional same-name stylesheet is independent of any archive entry with the same key.
    func baseStylesheet(limit: Int) -> String? {
        if let cachedBase { return cachedBase.sourceBytes <= limit ? cachedBase.text : nil }
        guard let source = readFile(baseCSS, limit: limit), let text = decode(source) else { return nil }
        cachedBase = (text, source.data.count)
        return text
    }

    func dataURI(for key: String, relativeTo directory: String?, budget: inout MDictResourceBudget) -> String? {
        guard let path = ResourcePath(key, relativeTo: directory) else { return nil }
        let mime = Self.mimeTypes[path.fileExtension] ?? "application/octet-stream"
        if let cached = dataURIs[path] {
            guard budget.reserve(cached.utf8.count, for: mime) else { return nil }
            dataURIs.touch(path)
            return cached
        }
        let prefix = "data:\(mime);base64,"
        let limit = budget.rawLimit(for: mime, prefix: prefix.utf8.count)
        guard limit > 0, let data = resource(for: path, limit: limit)?.data else { return nil }
        let size = prefix.utf8.count + (data.count + 2) / 3 * 4
        guard budget.reserve(size, for: mime) else { return nil }
        let result = prefix + data.base64EncodedString()
        dataURIs.insert(result, for: path, cost: size)
        return result
    }

    func scriptText(for key: String, limit: Int) -> String? {
        guard let path = ResourcePath(key),
              let resource = resource(for: path, textExtension: "js", limit: limit)
        else { return nil }
        return decode(resource)
    }

    func stylesheet(for key: String, limit: Int) -> Stylesheet? {
        guard let path = ResourcePath(key) else { return nil }
        if let cached = stylesheets[path] {
            guard cached.sourceBytes <= limit, cached.text.utf8.count <= limit else { return nil }
            stylesheets.touch(path)
            return cached
        }
        guard let source = resource(for: path, textExtension: "css", limit: limit),
              let text = decode(source) else { return nil }
        let sheet = Stylesheet(
            text: text,
            directory: path.directory,
            isBaseFile: source.isBaseFile,
            sourceBytes: source.data.count
        )
        // Cache source text only. Resolving URLs here would bake one entry's budget into the next.
        if text.utf8.count <= 2 * 1024 * 1024 {
            stylesheets.insert(sheet, for: path, cost: text.utf8.count)
        }
        return sheet
    }

    // MARK: Private

    private typealias Source = (data: Data, isFile: Bool, isBaseFile: Bool)
    private enum ReadError: Error { case overBudget }

    private static let mimeTypes = [
        "apng": "image/apng", "avif": "image/avif", "bmp": "image/bmp", "gif": "image/gif",
        "ico": "image/x-icon", "jpeg": "image/jpeg", "jpg": "image/jpeg", "png": "image/png",
        "svg": "image/svg+xml", "webp": "image/webp", "aac": "audio/aac", "m4a": "audio/mp4",
        "mp3": "audio/mpeg", "oga": "audio/ogg", "ogg": "audio/ogg", "wav": "audio/wav",
        "m4v": "video/mp4", "mov": "video/quicktime", "mp4": "video/mp4", "ogv": "video/ogg",
        "webm": "video/webm", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
    ]

    private var cachedBase: (text: String, sourceBytes: Int)?

    private let root: String?
    private let baseCSS: String
    private let mddURLs: [URL]
    private let encoding: String.Encoding
    private let access: MDictResourceAccess?
    private var dataURIs = ResourceCache<String>(limit: 32 * 1024 * 1024)
    private var stylesheets = ResourceCache<Stylesheet>(limit: 4 * 1024 * 1024)
    private var archiveMisses = ResourceCache<Bool>(limit: 512)

    private lazy var readers: [MDictReader] = mddURLs.compactMap { url in
        do {
            return try MDictReader(url: url)
        } catch {
            logError("MDictDictionary: failed to load MDD \(url.path): \(error)")
            return nil
        }
    }

    private func archiveData(for path: ResourcePath, limit: Int) throws -> Data? {
        if archiveMisses[path] != nil {
            archiveMisses.touch(path)
            return nil
        }
        for keys in [path.archiveKeys, path.rootKeys] where !keys.isEmpty {
            for reader in readers {
                for key in keys {
                    for entry in try reader.matchingEntries(for: key) {
                        let span = try reader.recordSpan(for: entry)
                        guard span.size > 0 else { continue }
                        // An oversized hit still shadows lower-priority archives and files.
                        guard span.size <= limit else { throw ReadError.overBudget }
                        return try reader.readRecord(at: span.offset, size: span.size)
                    }
                }
            }
        }
        archiveMisses.insert(true, for: path, cost: 1)
        return nil
    }

    private func resource(for path: ResourcePath, textExtension: String? = nil, limit: Int) -> Source? {
        guard limit > 0 else { return nil }
        do {
            if let data = try archiveData(for: path, limit: limit) { return (data, false, false) }
        } catch {
            return nil
        }
        // A media reference (e.g. @import url(...)) cannot read a script or stylesheet.
        let ext = path.fileExtension
        guard !path.isRooted, textExtension.map({ ext == $0 }) ?? (Self.mimeTypes[ext] != nil) else { return nil }
        return readFile(path.normalized, limit: limit)
    }

    private func readFile(_ relativePath: String, limit: Int) -> Source? {
        guard limit > 0, let root else { return nil }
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
              info.st_size > 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size
        else { return nil }
        var base = stat()
        let isBase = relativePath == baseCSS || (
            relativePath.caseInsensitiveCompare(baseCSS) == .orderedSame &&
                lstat(root + "/" + baseCSS, &base) == 0 && base.st_dev == info.st_dev && base.st_ino == info.st_ino
        )
        return (data, true, isBase)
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
