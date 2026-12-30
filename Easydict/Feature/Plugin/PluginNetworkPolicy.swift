//
//  PluginNetworkPolicy.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Darwin
import Defaults
import Foundation

// MARK: - PluginNetworkRule

/// An explicit origin, method, and path allowlist rule for host-proxied plugin HTTP requests.
struct PluginNetworkRule: Equatable, Sendable {
    // MARK: Lifecycle

    init(
        scheme: String = "https",
        host: String,
        port: Int? = nil,
        allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"],
        allowedPathPrefixes: [String] = ["/"]
    ) {
        self.scheme = scheme.lowercased()
        self.host = Self.normalizeHost(host)
        self.port = port
        self.allowedMethods = Set(allowedMethods.map { $0.uppercased() })
        self.allowedPathPrefixes = allowedPathPrefixes
    }

    // MARK: Internal

    let scheme: String
    let host: String
    let port: Int?
    let allowedMethods: Set<String>
    let allowedPathPrefixes: [String]

    var effectivePort: Int {
        if let port { return port }
        return scheme == "http" ? 80 : 443
    }

    static func normalizeHost(_ host: String) -> String {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("["), normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        if normalized.contains(":"), !normalized.contains("%") {
            var addr6 = in6_addr()
            if inet_pton(AF_INET6, normalized, &addr6) == 1 {
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &addr6, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    normalized = String(cString: buffer).lowercased()
                }
            }
        }
        return normalized
    }

    func matches(scheme: String, host: String, port: Int, method: String, path: String) -> Bool {
        guard self.scheme == scheme,
              self.host == host,
              effectivePort == port,
              allowedMethods.contains(method)
        else {
            return false
        }

        let normalizedPath = path.isEmpty ? "/" : path
        return allowedPathPrefixes.contains { prefix in
            if prefix == "/" { return true }
            if normalizedPath == prefix { return true }
            let boundaryPrefix = prefix.hasSuffix("/") ? prefix : "\(prefix)/"
            return normalizedPath.hasPrefix(boundaryPrefix)
        }
    }
}

// MARK: - PluginNetworkPolicy

/// Validates outbound plugin HTTP requests against origin/method/path allowlists
/// while unconditionally blocking Easydict's own `VaporServer` listening port.
struct PluginNetworkPolicy: Equatable, Sendable {
    // MARK: Lifecycle

    init(
        rules: [PluginNetworkRule] = [],
        blockedLocalPorts: Set<Int>? = nil
    ) {
        self.rules = rules
        self.blockedLocalPorts = blockedLocalPorts
    }

    // MARK: Internal

    let rules: [PluginNetworkRule]

    /// Optional explicit override for blocked loopback ports. When `nil`, dynamically reads
    /// Easydict's configured `VaporServer` port (`Defaults[.httpPort]`, fallback `8080`).
    let blockedLocalPorts: Set<Int>?

    static func currentVaporServerPort() -> Int {
        Int(Defaults[.httpPort]) ?? 8080
    }

    /// Returns `true` when `host` uses a non-canonical IPv4/IPv6 representation that could
    /// bypass naive string checks (decimal/hex integer IPs like `2130706433` or `0x7f000001`,
    /// short-form IPv4 like `127.1`, octal octets like `0177.0.0.1`, or IPv6 zone IDs).
    static func isNonCanonicalIPHost(_ rawHost: String) -> Bool {
        let host = PluginNetworkRule.normalizeHost(rawHost)
        guard !host.isEmpty else { return false }

        if host.contains(":") {
            if host.contains("%") { return true }
            var addr6 = in6_addr()
            return inet_pton(AF_INET6, host, &addr6) != 1
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 1 {
            let label = String(labels[0])
            if !label.isEmpty, label.allSatisfy(\.isASCII), label.allSatisfy(\.isNumber) {
                return true
            }
            if label.hasPrefix("0x"), label.count > 2,
               label.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                return true
            }
            return false
        }

        let allNumericLike = labels.allSatisfy { segment in
            guard !segment.isEmpty else { return false }
            let str = String(segment)
            if str.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return true
            }
            if str.hasPrefix("0x"), str.count > 2,
               str.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                return true
            }
            return false
        }

        guard allNumericLike else { return false }

        // Dotted-quad IPv4 must have exactly 4 decimal octets in 0...255 without leading zeros or hex.
        if labels.count != 4 {
            return true
        }
        for label in labels {
            let str = String(label)
            if str.hasPrefix("0x") { return true }
            if str.count > 1, str.hasPrefix("0") { return true }
            if UInt8(str) == nil { return true }
        }
        return false
    }

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = PluginNetworkRule.normalizeHost(rawHost)
        guard !host.isEmpty, !isNonCanonicalIPHost(host) else { return false }

        if host == "localhost" || host.hasSuffix(".localhost") {
            return true
        }

        if let octets = parseCanonicalIPv4(host) {
            return octets.0 == 127 || octets.0 == 0
        }

        if let bytes = parseIPv6Bytes(host) {
            // Unspecified `::` (all zeros) can reach localhost on macOS/BSD.
            if bytes.allSatisfy({ $0 == 0 }) {
                return true
            }
            // Loopback `::1` (including expanded `0:0:0:0:0:0:0:1`).
            if bytes[0 ..< 15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                return true
            }
            // IPv4-mapped IPv6 `::ffff:0:0/96` -> check mapped IPv4 (`127.0.0.0/8` or `0.0.0.0/8`).
            if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
                return bytes[12] == 127 || bytes[12] == 0
            }
            // Deprecated IPv4-compatible IPv6 `::127.x.x.x`.
            if bytes[0 ..< 12].allSatisfy({ $0 == 0 }), bytes[12] == 127 {
                return true
            }
        }

        return false
    }

    static func isPrivateOrIntranetHost(_ rawHost: String) -> Bool {
        let host = PluginNetworkRule.normalizeHost(rawHost)
        guard !host.isEmpty, !isNonCanonicalIPHost(host) else { return false }

        if isLoopbackHost(host) {
            return true
        }

        if let octets = parseCanonicalIPv4(host) {
            return isPrivateIPv4(octets)
        }

        if let bytes = parseIPv6Bytes(host) {
            if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
                return isPrivateIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
            }
            // Unique local `fc00::/7` or link-local `fe80::/10`.
            if (bytes[0] & 0xFE) == 0xFC { return true }
            if bytes[0] == 0xFE, (bytes[1] & 0xC0) == 0x80 { return true }
            return false
        }

        if host.hasSuffix(".local") || !host.contains(".") {
            return true
        }
        return false
    }

    static func normalizedOrigin(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host,
              !rawHost.isEmpty
        else {
            return nil
        }
        let host = PluginNetworkRule.normalizeHost(rawHost)
        let defaultPort = scheme == "http" ? 80 : 443
        let port = url.port ?? defaultPort
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if port == defaultPort {
            return "\(scheme)://\(formattedHost)"
        }
        return "\(scheme)://\(formattedHost):\(port)"
    }

    func validate(url: URL, method: String) throws {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http"
        else {
            throw PluginError(code: .httpBlocked, message: "Only http and https URLs are allowed.")
        }

        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw PluginError(code: .httpBlocked, message: "URL is missing a valid host.")
        }

        let normalizedHost = PluginNetworkRule.normalizeHost(rawHost)
        if Self.isNonCanonicalIPHost(normalizedHost) {
            throw PluginError(
                code: .httpBlocked,
                message: "Non-canonical IP host '\(normalizedHost)' is forbidden."
            )
        }
        let effectivePort = url.port ?? (scheme == "http" ? 80 : 443)
        let normalizedMethod = method.uppercased()
        let path = url.path.isEmpty ? "/" : url.path

        // Unconditionally block Easydict's own VaporServer listening port on all loopback addresses,
        // even if a plugin manifest attempts to allowlist it.
        let blockedPorts = blockedLocalPorts ?? [Self.currentVaporServerPort()]
        if Self.isLoopbackHost(normalizedHost), blockedPorts.contains(effectivePort) {
            throw PluginError(
                code: .httpBlocked,
                message: "Access to Easydict's local HTTP server port \(effectivePort) is forbidden."
            )
        }

        // Plain HTTP is strictly limited to explicitly allowlisted loopback or intranet host:port rules.
        if scheme == "http", !Self.isPrivateOrIntranetHost(normalizedHost) {
            throw PluginError(
                code: .httpBlocked,
                message: "Plain HTTP is forbidden for public host '\(normalizedHost)'; use HTTPS."
            )
        }

        let isAllowed = rules.contains { rule in
            if scheme == "http", rule.port == nil {
                return false
            }
            return rule.matches(
                scheme: scheme,
                host: normalizedHost,
                port: effectivePort,
                method: normalizedMethod,
                path: path
            )
        }

        guard isAllowed else {
            throw PluginError(
                code: .httpBlocked,
                message: "Request \(normalizedMethod) \(url.absoluteString) is not permitted by plugin network policy."
            )
        }
    }

    // MARK: Private

    private static func parseCanonicalIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        guard !host.contains(":") else { return nil }
        var addr4 = in_addr()
        guard inet_pton(AF_INET, host, &addr4) == 1 else { return nil }
        let ip = UInt32(bigEndian: addr4.s_addr)
        return (
            UInt8((ip >> 24) & 0xFF),
            UInt8((ip >> 16) & 0xFF),
            UInt8((ip >> 8) & 0xFF),
            UInt8(ip & 0xFF)
        )
    }

    private static func parseIPv6Bytes(_ host: String) -> [UInt8]? {
        guard host.contains(":") else { return nil }
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, host, &addr6) == 1 else { return nil }
        return withUnsafeBytes(of: addr6) { Array($0) }
    }

    private static func isPrivateIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        if octets.0 == 10 { return true }
        if octets.0 == 192, octets.1 == 168 { return true }
        if octets.0 == 172, (16 ... 31).contains(octets.1) { return true }
        if octets.0 == 169, octets.1 == 254 { return true }
        return false
    }
}

// MARK: - PluginCredential

/// Host-side credentials injected into outbound HTTP requests or used by host crypto helpers.
/// Raw secret values never cross the XPC boundary into `PluginRunner`.
enum PluginCredential: Equatable, Sendable {
    case bearer(token: String, allowedOrigin: String)
    case header(name: String, value: String, allowedOrigin: String)
    case query(name: String, value: String, allowedOrigin: String)
    case secret(value: String)
}

// MARK: - PluginCredentialStore

/// Thread-safe host-side credential registry for plugin HTTP auth and crypto signing.
final class PluginCredentialStore: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    func setCredential(_ credential: PluginCredential, pluginID: String, credentialID: String) {
        lock.withLock {
            storage[Key(pluginID: pluginID, credentialID: credentialID)] = credential
        }
    }

    func removeCredential(pluginID: String, credentialID: String) {
        lock.withLock {
            _ = storage.removeValue(forKey: Key(pluginID: pluginID, credentialID: credentialID))
        }
    }

    func credential(pluginID: String, credentialID: String) -> PluginCredential? {
        lock.withLock {
            storage[Key(pluginID: pluginID, credentialID: credentialID)]
        }
    }

    // MARK: Private

    private struct Key: Hashable {
        let pluginID: String
        let credentialID: String
    }

    private let lock = NSLock()
    private var storage: [Key: PluginCredential] = [:]
}
