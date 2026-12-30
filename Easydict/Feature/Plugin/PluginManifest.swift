//
//  PluginManifest.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginAuthor

struct PluginAuthor: Codable, Equatable, Sendable {
    // MARK: Internal

    var name: String
    var url: String?

    func encode(to encoder: Encoder) throws {
        if let url {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(url, forKey: .url)
        } else {
            var single = encoder.singleValueContainer()
            try single.encode(name)
        }
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey { case name, url }
}

extension PluginAuthor {
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let stringName = try? single.decode(String.self) {
            self.name = stringName
            self.url = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
    }
}

// MARK: - PluginNetworkScope

enum PluginNetworkScope: String, Codable, CaseIterable, Hashable, Sendable {
    case publicHTTPS = "public-https"
    case loopback
    case intranet
}

// MARK: - PluginManifestNetworkRule

struct PluginManifestNetworkRule: Codable, Equatable, Sendable {
    // MARK: Internal

    var scope: PluginNetworkScope = .publicHTTPS
    var origin: String
    var methods: [String]
    var paths: [String]?
    var reason: String?

    func toPolicyRule() -> PluginNetworkRule? {
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty
        else {
            return nil
        }
        return PluginNetworkRule(
            scheme: scheme,
            host: host,
            port: url.port,
            allowedMethods: Set(methods.map { $0.uppercased() }),
            allowedPathPrefixes: paths ?? ["/"]
        )
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey { case scope, origin, methods, paths, reason }
}

extension PluginManifestNetworkRule {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.scope = try container.decodeIfPresent(PluginNetworkScope.self, forKey: .scope) ?? .publicHTTPS
        self.origin = try container.decode(String.self, forKey: .origin)
        self.methods = try container.decode([String].self, forKey: .methods)
        self.paths = try container.decodeIfPresent([String].self, forKey: .paths)
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }
}

// MARK: - PluginSigningAlgorithm

enum PluginSigningAlgorithm: String, Codable, CaseIterable, Hashable, Sendable {
    case hmacSHA256 = "hmac-sha256"
    case sha256
    case md5
}

// MARK: - PluginSecretPermissions

struct PluginSecretPermissions: Codable, Equatable, Sendable {
    var signing: [PluginSigningAlgorithm]?
    var allowDirectRead: Bool?
    var directReadReason: String?
}

// MARK: - PluginPermissions

struct PluginPermissions: Codable, Equatable, Sendable {
    // MARK: Internal

    var network: [PluginManifestNetworkRule]?
    var secrets: PluginSecretPermissions?
    var storage: Bool?
    var clipboard: [String]?
    var context: [String]?
    var ui: [String]?
    var services: [String]?
    var allowAllBuiltInServices = false
    var vocabulary: [String]?

    var allowsStorage: Bool { storage == true }

    func allowsClipboard(_ scope: String) -> Bool { (clipboard ?? []).contains(scope) }
    func allowsUI(_ scope: String) -> Bool { (ui ?? []).contains(scope) }
    func allowsVocabulary(_ scope: String) -> Bool { (vocabulary ?? []).contains(scope) }

    func allowsService(_ serviceID: String) -> Bool {
        let trimmed = serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.lowercased().hasPrefix("plugin.") else { return false }
        if allowAllBuiltInServices { return true }
        return (services ?? []).contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(network, forKey: .network)
        try container.encodeIfPresent(secrets, forKey: .secrets)
        try container.encodeIfPresent(storage, forKey: .storage)
        try container.encodeIfPresent(clipboard, forKey: .clipboard)
        try container.encodeIfPresent(context, forKey: .context)
        try container.encodeIfPresent(ui, forKey: .ui)
        if allowAllBuiltInServices {
            try container.encode(true, forKey: .services)
        } else {
            try container.encodeIfPresent(services, forKey: .services)
        }
        try container.encodeIfPresent(vocabulary, forKey: .vocabulary)
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey {
        case network, secrets, storage, clipboard, context, ui, services, vocabulary
    }

    private static func decodeScopesOrBool(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        trueScopes: [String]
    ) throws
        -> [String]? {
        if let boolValue = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return boolValue ? trueScopes : nil
        }
        return try container.decodeIfPresent([String].self, forKey: key)
    }
}

extension PluginPermissions {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.network = try container.decodeIfPresent([PluginManifestNetworkRule].self, forKey: .network)
        self.secrets = try container.decodeIfPresent(PluginSecretPermissions.self, forKey: .secrets)
        self.storage = try container.decodeIfPresent(Bool.self, forKey: .storage)
        self.clipboard = try Self.decodeScopesOrBool(from: container, forKey: .clipboard, trueScopes: ["write"])
        self.context = try Self.decodeScopesOrBool(
            from: container,
            forKey: .context,
            trueScopes: ["result", "query-result"]
        )
        self.ui = try Self.decodeScopesOrBool(from: container, forKey: .ui, trueScopes: ["toast", "text", "query"])
        self.vocabulary = try Self.decodeScopesOrBool(from: container, forKey: .vocabulary, trueScopes: ["add"])
        if let boolServices = try? container.decodeIfPresent(Bool.self, forKey: .services) {
            self.allowAllBuiltInServices = boolServices
            self.services = boolServices ? ["detectLanguage", "speak"] : nil
        } else {
            self.allowAllBuiltInServices = false
            self.services = try container.decodeIfPresent([String].self, forKey: .services)
        }
    }
}

// MARK: - PluginServiceCapability

enum PluginServiceCapability: String, Codable, CaseIterable, Hashable, Sendable {
    case translate
    case dictionary
}

// MARK: - PluginServiceDefinition

struct PluginServiceDefinition: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var capabilities: [PluginServiceCapability]
    var supportedLanguages: [String]?
    var streaming: Bool?

    var isStreaming: Bool { streaming == true }
}

// MARK: - PluginActionContextType

enum PluginActionContextType: String, Codable, CaseIterable, Hashable, Sendable {
    case result
    case queryResult = "query-result"
    case inputText = "input-text"
    case selection
}

// MARK: - PluginActionWhen

/// Declarative activation condition evaluated purely in Swift without invoking JavaScript.
struct PluginActionWhen: Codable, Equatable, Sendable {
    // MARK: Internal

    var hasResult: Bool?
    var queryType: [String]?

    // MARK: Private

    private enum CodingKeys: String, CodingKey { case hasResult, queryType }
}

extension PluginActionWhen {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hasResult = try container.decodeIfPresent(Bool.self, forKey: .hasResult)
        if let single = try? container.decodeIfPresent(String.self, forKey: .queryType) {
            self.queryType = [single]
        } else {
            self.queryType = try container.decodeIfPresent([String].self, forKey: .queryType)
        }
    }
}

// MARK: - PluginActionDefinition

struct PluginActionDefinition: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var description: String?
    var handler: String?
    var contexts: [PluginActionContextType]?
    var when: PluginActionWhen?
    var icon: String?

    var resolvedHandlerName: String {
        if let handler, !handler.isEmpty { return handler }
        return id
    }
}

// MARK: - PluginOptionType

enum PluginOptionType: String, Codable, CaseIterable, Hashable, Sendable {
    case text, secret, boolean, select, number, textarea
}

// MARK: - PluginSelectChoice

struct PluginSelectChoice: Codable, Equatable, Sendable {
    var value: String
    var label: String
}

// MARK: - PluginOptionField

struct PluginOptionField: Codable, Equatable, Sendable, Identifiable {
    // MARK: Internal

    var key: String
    var type: PluginOptionType
    var title: String
    var description: String?
    var required: Bool?
    var placeholder: String?
    var defaultValue: PluginOptionValue?
    var options: [PluginSelectChoice]?
    var min: Double?
    var max: Double?
    var step: Double?

    var id: String { key }
    var isRequired: Bool { required == true }

    // MARK: Private

    private enum CodingKeys: String, CodingKey {
        case key, type, title, description, required, placeholder
        case defaultValue = "default"
        case options, min, max, step
    }
}

// MARK: - PluginManifest

/// Codable representation of `manifest.json` aligned with `docs/plugins/manifest.schema.json`.
struct PluginManifest: Codable, Equatable, Sendable {
    // MARK: Internal

    var schema: String?
    var manifestVersion = 1
    var apiVersion = 1
    var id: String
    var name: String
    var version: String
    var description: String?
    var author: PluginAuthor?
    var homepage: String?
    var minAppVersion: String?
    var main: String
    var icon: String?
    var permissions: PluginPermissions?
    var services: [PluginServiceDefinition] = []
    var actions: [PluginActionDefinition]?
    var options: [PluginOptionField]?

    var hasStreamingService: Bool { services.contains(where: \.isStreaming) }
    var primaryService: PluginServiceDefinition? { services.first }
    var serviceType: ServiceType { ServiceType(rawValue: "plugin.\(id)") }
    var requestedNetworkScopes: Set<PluginNetworkScope> { Set((permissions?.network ?? []).map(\.scope)) }

    var requiresBuiltInServicesPermission: Bool {
        guard let permissions else { return false }
        return permissions.allowAllBuiltInServices || !(permissions.services ?? []).isEmpty
    }

    var hasExtendedPermissions: Bool {
        guard let permissions else { return false }
        return permissions.allowsStorage
            || !(permissions.clipboard ?? []).isEmpty
            || !(permissions.context ?? []).isEmpty
            || !(permissions.ui ?? []).isEmpty
            || requiresBuiltInServicesPermission
            || !(permissions.vocabulary ?? []).isEmpty
    }

    var requiresLoopbackOrIntranetPermission: Bool {
        requestedNetworkScopes.contains(.loopback) || requestedNetworkScopes.contains(.intranet)
    }

    var requiresDirectSecretRead: Bool { permissions?.secrets?.allowDirectRead == true }
    var secretOptionFields: [PluginOptionField] { (options ?? []).filter { $0.type == .secret } }
    var nonSecretOptionFields: [PluginOptionField] { (options ?? []).filter { $0.type != .secret } }
    var apiKeyRequirement: ServiceAPIKeyRequirement {
        secretOptionFields.contains(where: \.isRequired) ? .userProvided : .none
    }

    /// Builds a runtime `PluginNetworkPolicy` filtered to the scopes approved by the user.
    func makeNetworkPolicy(
        approvedScopes: Set<PluginNetworkScope> = [.publicHTTPS],
        blockedLocalPorts: Set<Int>? = nil
    )
        -> PluginNetworkPolicy {
        let effectiveScopes = approvedScopes.union([.publicHTTPS])
        let rules = (permissions?.network ?? []).compactMap { rule -> PluginNetworkRule? in
            guard effectiveScopes.contains(rule.scope) else { return nil }
            return rule.toPolicyRule()
        }
        return PluginNetworkPolicy(rules: rules, blockedLocalPorts: blockedLocalPorts)
    }

    // MARK: Private

    private enum CodingKeys: String, CodingKey {
        case schema = "$schema"
        case manifestVersion, apiVersion, id, name, version, description, author, homepage
        case minAppVersion, main, icon, permissions, services, actions, options
    }
}

extension PluginManifest {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try container.decodeIfPresent(String.self, forKey: .schema)
        self.manifestVersion = try container.decode(Int.self, forKey: .manifestVersion)
        self.apiVersion = try container.decode(Int.self, forKey: .apiVersion)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.author = try container.decodeIfPresent(PluginAuthor.self, forKey: .author)
        self.homepage = try container.decodeIfPresent(String.self, forKey: .homepage)
        self.minAppVersion = try container.decodeIfPresent(String.self, forKey: .minAppVersion)
        self.main = try container.decode(String.self, forKey: .main)
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon)
        self.permissions = try container.decodeIfPresent(PluginPermissions.self, forKey: .permissions)
        self.services = try container.decodeIfPresent([PluginServiceDefinition].self, forKey: .services) ?? []
        self.actions = try container.decodeIfPresent([PluginActionDefinition].self, forKey: .actions)
        self.options = try container.decodeIfPresent([PluginOptionField].self, forKey: .options)
    }
}
