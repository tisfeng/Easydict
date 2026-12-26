//
//  CLISocketPath.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Foundation

// MARK: - CLISocketPath

/// Computes the local Unix domain socket path shared by Easydict and the `easydict` CLI.
/// Uses the per-user Darwin temporary directory (`confstr(_CS_DARWIN_USER_TEMP_DIR)`) so
/// paths stay well below macOS's 104-byte `sockaddr_un.sun_path` limit, remain isolated
/// per user (`0700`), and separate Release and Debug app bundles automatically.
enum CLISocketPath {
    // MARK: Internal

    static let environmentOverrideKey = "EASYDICT_SOCKET"
    static let maxUnixSocketPathBytes = 104

    /// Returns the socket path for the given bundle identifier, honoring `EASYDICT_SOCKET`.
    static func socketPath(
        forBundleIdentifier bundleIdentifier: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    )
        -> String {
        if let override = environment[environmentOverrideKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }

        let baseDirectory = darwinUserTempDirectory()
        let filename = "\(sanitizedBundleIdentifier(bundleIdentifier)).sock"
        let candidate = (baseDirectory as NSString).appendingPathComponent(filename)

        if candidate.utf8.count < maxUnixSocketPathBytes {
            return candidate
        }

        // Fall back to a compact deterministic suffix when the directory path is unusually long.
        let compactHash = fnv1a64Hex(bundleIdentifier)
        let compactCandidate = (baseDirectory as NSString)
            .appendingPathComponent("ed-\(compactHash).sock")
        if compactCandidate.utf8.count < maxUnixSocketPathBytes {
            return compactCandidate
        }

        return "/tmp/ed-\(geteuid())-\(compactHash).sock"
    }

    static func darwinUserTempDirectory() -> String {
        let requiredSize = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        if requiredSize > 1 {
            var buffer = [CChar](repeating: 0, count: requiredSize)
            let written = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, requiredSize)
            if written > 1 {
                let path = String(cString: buffer)
                if !path.isEmpty {
                    return (path as NSString).standardizingPath
                }
            }
        }
        return (NSTemporaryDirectory() as NSString).standardizingPath
    }

    // MARK: Private

    private static func sanitizedBundleIdentifier(_ bundleIdentifier: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let sanitized = bundleIdentifier.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let result = String(sanitized)
        return result.isEmpty ? "com.izual.Easydict" : result
    }

    private static func fnv1a64Hex(_ input: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }
}
