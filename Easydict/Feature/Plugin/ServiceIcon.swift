//
//  ServiceIcon.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation
import ImageIO
import SFSafeSymbols

// MARK: - ServiceIcon

/// Unified icon abstraction across built-in Asset Catalog icons, validated plugin PNGs,
/// and SF Symbol fallbacks.
public enum ServiceIcon: Equatable, Hashable, Sendable {
    case asset(String)
    case plugin(URL)
    case system(String)

    // MARK: Public

    public static let defaultPluginFallbackSymbol = "puzzlepiece.extension"
    public static let maxPluginIconBytes = 512 * 1024
    public static let maxPluginIconPixelDimension = 512

    public static func systemSymbolImage(named name: String) -> NSImage {
        let symbol = SFSymbol(rawValue: name)
        return NSImage(systemSymbol: symbol, accessibilityDescription: nil)
    }

    /// Resolves this icon into an `NSImage` with safe PNG validation, thumbnail caching,
    /// and automatic SF Symbol fallback for missing or invalid plugin icons.
    public func resolveNSImage(maxPixelSize: Int = 64) -> NSImage {
        switch self {
        case let .asset(name):
            if let image = NSImage(named: name) {
                return image
            }
            return Self.systemSymbolImage(named: Self.defaultPluginFallbackSymbol)
        case let .plugin(url):
            if let cachedOrLoaded = PluginIconCache.shared.image(for: url, maxPixelSize: maxPixelSize) {
                return cachedOrLoaded
            }
            return Self.systemSymbolImage(named: Self.defaultPluginFallbackSymbol)
        case let .system(symbolName):
            return Self.systemSymbolImage(named: symbolName)
        }
    }
}

// MARK: - PluginIconValidationError

public enum PluginIconValidationError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case fileTooLarge(bytes: Int, limit: Int)
    case invalidPNGFormat
    case dimensionsOutOfBounds(width: Int, height: Int, maxDimension: Int)

    // MARK: Public

    public var errorDescription: String? {
        switch self {
        case let .fileNotFound(path):
            "Plugin icon file not found: \(path)"
        case let .fileTooLarge(bytes, limit):
            "Plugin icon (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case .invalidPNGFormat:
            "Plugin icon is not a valid PNG image."
        case let .dimensionsOutOfBounds(width, height, maxDimension):
            "Plugin icon dimensions (\(width)x\(height)) exceed the \(maxDimension)x\(maxDimension) limit."
        }
    }
}

// MARK: - PluginIconValidator

public enum PluginIconValidator {
    // MARK: Public

    /// Validates that a file at `url` is a genuine PNG within file size and pixel dimension limits
    /// without fully decoding the bitmap into memory.
    @discardableResult
    public static func validatePNG(
        at url: URL,
        maxBytes: Int = ServiceIcon.maxPluginIconBytes,
        maxPixelDimension: Int = ServiceIcon.maxPluginIconPixelDimension
    ) throws
        -> (width: Int, height: Int) {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw PluginIconValidationError.fileNotFound(url.lastPathComponent)
        }

        if (attributes[.type] as? FileAttributeType) != .typeRegular {
            throw PluginIconValidationError.invalidPNGFormat
        }

        let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0, fileSize <= maxBytes else {
            throw PluginIconValidationError.fileTooLarge(bytes: fileSize, limit: maxBytes)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw PluginIconValidationError.fileNotFound(url.lastPathComponent)
        }

        return try validatePNGData(data, maxBytes: maxBytes, maxPixelDimension: maxPixelDimension)
    }

    @discardableResult
    public static func validatePNGData(
        _ data: Data,
        maxBytes: Int = ServiceIcon.maxPluginIconBytes,
        maxPixelDimension: Int = ServiceIcon.maxPluginIconPixelDimension
    ) throws
        -> (width: Int, height: Int) {
        guard data.count > pngSignature.count, data.count <= maxBytes else {
            throw PluginIconValidationError.fileTooLarge(bytes: data.count, limit: maxBytes)
        }
        guard data.prefix(pngSignature.count) == Data(pngSignature) else {
            throw PluginIconValidationError.invalidPNGFormat
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(source) as String?,
              typeIdentifier == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else {
            throw PluginIconValidationError.invalidPNGFormat
        }

        guard width > 0, height > 0, width <= maxPixelDimension, height <= maxPixelDimension else {
            throw PluginIconValidationError.dimensionsOutOfBounds(
                width: width,
                height: height,
                maxDimension: maxPixelDimension
            )
        }
        return (width, height)
    }

    /// Safely decodes a validated PNG as a bounded thumbnail `NSImage`.
    public static func loadThumbnail(
        at url: URL,
        maxPixelSize: Int = 64,
        maxBytes: Int = ServiceIcon.maxPluginIconBytes,
        maxPixelDimension: Int = ServiceIcon.maxPluginIconPixelDimension
    )
        -> NSImage? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              (try? validatePNGData(data, maxBytes: maxBytes, maxPixelDimension: maxPixelDimension)) != nil,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, min(maxPixelSize, maxPixelDimension)),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: Private

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
}

// MARK: - PluginIconCache

/// Thread-safe thumbnail cache for plugin icons, keyed by file URL, size, mtime, and target pixel size.
public final class PluginIconCache: @unchecked Sendable {
    // MARK: Lifecycle

    public init() {
        cache.countLimit = 128
    }

    // MARK: Public

    public static let shared = PluginIconCache()

    public func image(for url: URL, maxPixelSize: Int = 64) -> NSImage? {
        guard let cacheKey = makeCacheKey(for: url, maxPixelSize: maxPixelSize) else {
            return nil
        }
        if let cached = cache.object(forKey: cacheKey) {
            return cached
        }
        guard let decoded = PluginIconValidator.loadThumbnail(at: url, maxPixelSize: maxPixelSize) else {
            return nil
        }
        cache.setObject(decoded, forKey: cacheKey)
        return decoded
    }

    public func invalidateAll() {
        cache.removeAllObjects()
    }

    // MARK: Private

    private let cache = NSCache<NSString, NSImage>()

    private func makeCacheKey(for url: URL, maxPixelSize: Int) -> NSString? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.standardizedFileURL.path)|\(size)|\(mtime)|\(maxPixelSize)" as NSString
    }
}
