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

// MARK: - PluginNetworkPolicy

/// Validates outbound plugin HTTP requests against the plugin's boolean network permission
/// while unconditionally blocking Easydict's own `VaporServer` listening port on loopback.
struct PluginNetworkPolicy: Equatable, Sendable {
    // MARK: Internal

    var allowsNetwork = false
    var requiresHTTPS = false

    /// Optional explicit override for blocked loopback ports. When `nil`, dynamically reads
    /// both `VaporServer.shared.httpPort` (actual active listener) and `Defaults[.httpPort]`.
    var blockedLocalPorts: Set<Int>?

    static func currentVaporServerBlockedPorts() -> Set<Int> {
        var ports: Set<Int> = []
        if let active = VaporServer.activeListeningPort, active > 0 {
            ports.insert(active)
        }
        if let configured = Int(Defaults[.httpPort]), configured > 0 {
            ports.insert(configured)
        }
        if ports.isEmpty {
            ports.insert(8080)
        }
        return ports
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

    /// Rejects non-canonical IP encodings (`2130706433`, `0x7f000001`, `127.1`, `0177.0.0.1`, IPv6 zone IDs).
    static func isNonCanonicalIPHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return false }

        if host.contains(":") {
            if host.contains("%") { return true }
            var addr6 = in6_addr()
            return inet_pton(AF_INET6, host, &addr6) != 1
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isNumericOrHex: (Substring) -> Bool = { seg in
            let str = String(seg)
            guard !str.isEmpty else { return false }
            if str.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
            return str.hasPrefix("0x") && str.count > 2 && str.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        guard labels.allSatisfy(isNumericOrHex) else { return false }
        if labels.count != 4 { return true }
        return labels.contains { seg in
            let str = String(seg)
            return str.hasPrefix("0x") || (str.count > 1 && str.hasPrefix("0")) || UInt8(str) == nil
        }
    }

    static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty, !isNonCanonicalIPHost(host) else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }

        if !host.contains(":") {
            var addr4 = in_addr()
            if inet_pton(AF_INET, host, &addr4) == 1 {
                let firstOctet = UInt8((UInt32(bigEndian: addr4.s_addr) >> 24) & 0xFF)
                return firstOctet == 127 || firstOctet == 0
            }
            return false
        }

        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, host, &addr6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: addr6) { Array($0) }
        if bytes.allSatisfy({ $0 == 0 }) { return true }
        if bytes[0 ..< 15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return true }
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return bytes[12] == 127 || bytes[12] == 0
        }
        return bytes[0 ..< 12].allSatisfy { $0 == 0 } && bytes[12] == 127
    }

    static func normalizedOrigin(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host, !rawHost.isEmpty
        else { return nil }
        let host = normalizeHost(rawHost)
        let defaultPort = scheme == "http" ? 80 : 443
        let port = url.port ?? defaultPort
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        return port == defaultPort ? "\(scheme)://\(formattedHost)" : "\(scheme)://\(formattedHost):\(port)"
    }

    /// Validates that `url` is allowed by the plugin's network permission and does not target Easydict's local server.
    func validate(url: URL, method: String) throws {
        guard allowsNetwork else {
            throw PluginError(code: .httpBlocked, message: "Network access is not permitted by plugin manifest.")
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || (!requiresHTTPS && scheme == "http") else {
            throw PluginError(code: .httpBlocked, message: "Only http and https URLs are allowed.")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw PluginError(code: .httpBlocked, message: "URL is missing a valid host.")
        }

        let normalizedHost = Self.normalizeHost(rawHost)
        if Self.isNonCanonicalIPHost(normalizedHost) {
            throw PluginError(code: .httpBlocked, message: "Non-canonical IP host '\(normalizedHost)' is forbidden.")
        }

        let effectivePort = url.port ?? (scheme == "http" ? 80 : 443)
        let blockedPorts = blockedLocalPorts ?? Self.currentVaporServerBlockedPorts()
        if Self.isLoopbackHost(normalizedHost), blockedPorts.contains(effectivePort) {
            throw PluginError(
                code: .httpBlocked,
                message: "Access to Easydict's local HTTP server port \(effectivePort) is forbidden."
            )
        }
    }

    /// Resolves `url`'s host via DNS and rejects if any resolved IP is loopback targeting a blocked local port.
    func validateResolvedDestination(for url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host, !rawHost.isEmpty
        else { return }
        let effectivePort = url.port ?? (scheme == "http" ? 80 : 443)
        let blockedPorts = blockedLocalPorts ?? Self.currentVaporServerBlockedPorts()
        guard blockedPorts.contains(effectivePort) else { return }

        let host = Self.normalizeHost(rawHost)
        // Literal loopback hosts have already been rejected by validate(url:method:).
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            throw PluginError(code: .httpBlocked, message: "Cannot verify destination on port \(effectivePort).")
        }
        defer { freeaddrinfo(first) }

        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let current = ptr {
            if let ip = Self.numericIP(from: current.pointee.ai_addr, family: current.pointee.ai_family),
               Self.isLoopbackHost(ip) {
                throw PluginError(
                    code: .httpBlocked,
                    message: "Host '\(host)' resolved to loopback address \(ip) on blocked port \(effectivePort)."
                )
            }
            ptr = current.pointee.ai_next
        }
    }

    // MARK: Private

    private static func numericIP(from sockaddrPtr: UnsafeMutablePointer<sockaddr>?, family: Int32) -> String? {
        guard let sockaddrPtr else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len: socklen_t = family == AF_INET6
            ? socklen_t(MemoryLayout<sockaddr_in6>.size)
            : socklen_t(MemoryLayout<sockaddr_in>.size)
        guard getnameinfo(sockaddrPtr, len, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cString: buffer)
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
    // MARK: Internal

    func setCredential(_ credential: PluginCredential, pluginID: String, credentialID: String) {
        lock.withLock { storage[Key(pluginID: pluginID, credentialID: credentialID)] = credential }
    }

    func removeCredential(pluginID: String, credentialID: String) {
        lock.withLock { _ = storage.removeValue(forKey: Key(pluginID: pluginID, credentialID: credentialID)) }
    }

    func credential(pluginID: String, credentialID: String) -> PluginCredential? {
        lock.withLock { storage[Key(pluginID: pluginID, credentialID: credentialID)] }
    }

    // MARK: Private

    private struct Key: Hashable {
        let pluginID: String
        let credentialID: String
    }

    private let lock = NSLock()
    private var storage: [Key: PluginCredential] = [:]
}
