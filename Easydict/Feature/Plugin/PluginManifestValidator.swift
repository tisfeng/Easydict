//
//  PluginManifestValidator.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginManifestValidationError

enum PluginManifestValidationError: Error, LocalizedError, Equatable, Sendable {
    case invalidJSON(String)
    case unknownProperties(path: String, keys: [String])
    case invalidField(field: String, reason: String)

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case let .invalidJSON(detail):
            "Invalid manifest.json: \(detail)"
        case let .unknownProperties(path, keys):
            "Manifest contains unsupported properties at '\(path)': \(keys.sorted().joined(separator: ", "))."
        case let .invalidField(field, reason):
            "Invalid manifest field '\(field)': \(reason)"
        }
    }
}

// MARK: - PluginManifestValidator

/// Strictly validates raw `manifest.json` data and decoded `PluginManifest` models against
/// `docs/plugins/manifest.schema.json` and Phase 1 runtime safety invariants.
enum PluginManifestValidator {
    // MARK: Internal

    static func decodeAndValidate(from data: Data) throws -> PluginManifest {
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PluginManifestValidationError.invalidJSON(error.localizedDescription)
        }

        guard let rootDict = rawObject as? [String: Any] else {
            throw PluginManifestValidationError.invalidJSON("Root value must be a JSON object.")
        }

        try validateAllowedKeys(rootDict, allowed: rootAllowedKeys, path: "$")
        try validateNestedObjectKeys(in: rootDict)

        let manifest: PluginManifest
        do {
            manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        } catch {
            throw PluginManifestValidationError.invalidJSON(error.localizedDescription)
        }

        try validate(manifest)
        return manifest
    }

    static func validate(_ manifest: PluginManifest) throws {
        guard manifest.manifestVersion == 1 else {
            throw PluginManifestValidationError.invalidField(
                field: "manifestVersion",
                reason: "Must be 1."
            )
        }

        guard manifest.apiVersion == 1 else {
            throw PluginManifestValidationError.invalidField(
                field: "apiVersion",
                reason: "Must be 1."
            )
        }

        try validatePluginID(manifest.id)
        try validateNonBlankString(manifest.name, field: "name", minLength: 1, maxLength: 64)
        try validateRegex(
            manifest.version,
            pattern: semverPattern,
            field: "version",
            reason: "Must be valid semantic version (e.g. 1.0.0)."
        )

        if let description = manifest.description, description.count > 256 {
            throw PluginManifestValidationError.invalidField(
                field: "description",
                reason: "Must be at most 256 characters."
            )
        }

        if let author = manifest.author {
            try validateNonBlankString(author.name, field: "author.name", minLength: 1, maxLength: 128)
            if let urlString = author.url {
                try validateURI(urlString, field: "author.url")
            }
        }

        if let homepage = manifest.homepage {
            try validateURI(homepage, field: "homepage")
        }

        if let minAppVersion = manifest.minAppVersion {
            try validateRegex(
                minAppVersion,
                pattern: minAppVersionPattern,
                field: "minAppVersion",
                reason: "Must be a valid semantic version."
            )
        }

        try validateRelativePackagePath(
            manifest.main,
            field: "main",
            requiredExtension: "js",
            minLength: 4,
            maxLength: 128
        )

        if let icon = manifest.icon {
            try validateRelativePackagePath(
                icon,
                field: "icon",
                requiredExtension: "png",
                minLength: 5,
                maxLength: 128
            )
        }

        try validateServices(manifest.services, hasActions: !(manifest.actions ?? []).isEmpty)
        if let actions = manifest.actions {
            try validateActions(actions)
        }
        if let permissions = manifest.permissions {
            try validatePermissions(permissions)
        }
        if let options = manifest.options {
            try validateOptions(options)
        }
    }

    // MARK: Private

    private static let pluginIDPattern = #"^[a-z0-9][a-z0-9.-]{1,62}[a-z0-9]$"#
    private static let serviceIDPattern = #"^[a-z0-9][a-z0-9_-]{0,62}[a-z0-9]$"#
    private static let actionIDPattern = #"^[a-z0-9][a-z0-9._-]{0,62}[a-z0-9]$"#
    private static let jsIdentifierPattern = #"^[A-Za-z_$][A-Za-z0-9_$]*$"#
    private static let optionKeyPattern = #"^[A-Za-z][A-Za-z0-9_-]*$"#
    private static let semverPattern = #"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#
    private static let minAppVersionPattern = #"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z.-]+)?$"#
    private static let originPattern = #"^https?:\/\/(?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]+)(?::[1-9][0-9]{0,4})?$"#
    private static let relativePathSegmentPattern = #"^[A-Za-z0-9._-]+$"#

    private static let allowedHTTPMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"]
    private static let allowedClipboardScopes: Set<String> = ["write"]
    private static let allowedContextScopes: Set<String> = ["result", "query-result", "input-text", "selection"]
    private static let allowedUIScopes: Set<String> = ["toast", "text", "query"]
    private static let allowedVocabularyScopes: Set<String> = ["add"]
    private static let allowedQueryTypes: Set<String> = [
        "word",
        "sentence",
        "paragraph",
        "text",
        "dictionary",
        "translation",
    ]

    private static let rootAllowedKeys: Set<String> = [
        "$schema", "manifestVersion", "apiVersion", "id", "name", "version",
        "description", "author", "homepage", "minAppVersion", "main", "icon",
        "permissions", "services", "actions", "options",
    ]
    private static let authorAllowedKeys: Set<String> = ["name", "url"]
    private static let permissionsAllowedKeys: Set<String> = [
        "network", "secrets", "storage", "clipboard", "context", "ui", "services", "vocabulary",
    ]
    private static let networkRuleAllowedKeys: Set<String> = ["scope", "origin", "methods", "paths", "reason"]
    private static let secretPermissionsAllowedKeys: Set<String> = ["signing", "allowDirectRead", "directReadReason"]
    private static let serviceAllowedKeys: Set<String> = [
        "id",
        "name",
        "capabilities",
        "supportedLanguages",
        "streaming",
    ]
    private static let actionAllowedKeys: Set<String> = [
        "id", "title", "description", "handler", "contexts", "when", "icon",
    ]
    private static let actionWhenAllowedKeys: Set<String> = ["hasResult", "queryType"]
    private static let optionAllowedKeys: Set<String> = [
        "key", "type", "title", "description", "required", "placeholder",
        "default", "options", "min", "max", "step",
    ]
    private static let selectChoiceAllowedKeys: Set<String> = ["value", "label"]

    private static func validateAllowedKeys(
        _ dictionary: [String: Any],
        allowed: Set<String>,
        path: String
    ) throws {
        let unknown = dictionary.keys.filter { !allowed.contains($0) }
        if !unknown.isEmpty {
            throw PluginManifestValidationError.unknownProperties(path: path, keys: unknown)
        }
    }

    private static func validateNestedObjectKeys(in root: [String: Any]) throws {
        if let authorDict = root["author"] as? [String: Any] {
            try validateAllowedKeys(authorDict, allowed: authorAllowedKeys, path: "$.author")
        }

        if let permissions = root["permissions"] as? [String: Any] {
            try validateAllowedKeys(permissions, allowed: permissionsAllowedKeys, path: "$.permissions")
            if let network = permissions["network"] as? [[String: Any]] {
                for (index, rule) in network.enumerated() {
                    try validateAllowedKeys(
                        rule,
                        allowed: networkRuleAllowedKeys,
                        path: "$.permissions.network[\(index)]"
                    )
                }
            }
            if let secrets = permissions["secrets"] as? [String: Any] {
                try validateAllowedKeys(secrets, allowed: secretPermissionsAllowedKeys, path: "$.permissions.secrets")
            }
        }

        if let services = root["services"] as? [[String: Any]] {
            for (index, service) in services.enumerated() {
                try validateAllowedKeys(service, allowed: serviceAllowedKeys, path: "$.services[\(index)]")
            }
        }

        if let actions = root["actions"] as? [[String: Any]] {
            for (index, action) in actions.enumerated() {
                try validateAllowedKeys(action, allowed: actionAllowedKeys, path: "$.actions[\(index)]")
                if let whenDict = action["when"] as? [String: Any] {
                    try validateAllowedKeys(
                        whenDict,
                        allowed: actionWhenAllowedKeys,
                        path: "$.actions[\(index)].when"
                    )
                }
            }
        }

        if let options = root["options"] as? [[String: Any]] {
            for (index, option) in options.enumerated() {
                try validateAllowedKeys(option, allowed: optionAllowedKeys, path: "$.options[\(index)]")
                if let choices = option["options"] as? [[String: Any]] {
                    for (choiceIndex, choice) in choices.enumerated() {
                        try validateAllowedKeys(
                            choice,
                            allowed: selectChoiceAllowedKeys,
                            path: "$.options[\(index)].options[\(choiceIndex)]"
                        )
                    }
                }
            }
        }
    }

    private static func validatePluginID(_ id: String) throws {
        guard id.count >= 3, id.count <= 64 else {
            throw PluginManifestValidationError.invalidField(field: "id", reason: "Length must be between 3 and 64.")
        }
        guard !id.contains(".."), !id.contains("#") else {
            throw PluginManifestValidationError.invalidField(field: "id", reason: "Must not contain '..' or '#'.")
        }
        try validateRegex(
            id,
            pattern: pluginIDPattern,
            field: "id",
            reason: "Must use lowercase alphanumeric reverse-DNS or kebab-case format."
        )
    }

    private static func validateRelativePackagePath(
        _ path: String,
        field: String,
        requiredExtension: String,
        minLength: Int,
        maxLength: Int
    ) throws {
        guard path.count >= minLength, path.count <= maxLength else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Path length must be between \(minLength) and \(maxLength)."
            )
        }
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("..") else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Path must be relative inside the package without '..' or leading '/'."
            )
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty,
              segments.allSatisfy({ segment in
                  let str = String(segment)
                  return !str.isEmpty
                      && str != "."
                      && str != ".."
                      && matches(str, pattern: relativePathSegmentPattern)
              })
        else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Path contains invalid characters or empty path segments."
            )
        }
        guard path.lowercased().hasSuffix(".\(requiredExtension)") else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Must end with '.\(requiredExtension)'."
            )
        }
    }

    private static func validateServices(_ services: [PluginServiceDefinition], hasActions: Bool) throws {
        if services.isEmpty, hasActions {
            return
        }
        guard services.count == 1, let service = services.first else {
            throw PluginManifestValidationError.invalidField(
                field: "services",
                reason: "Manifest must declare exactly 1 service (or at least 1 action)."
            )
        }

        guard service.id.count >= 2, service.id.count <= 64,
              !service.id.contains("."), !service.id.contains("#"),
              matches(service.id, pattern: serviceIDPattern)
        else {
            throw PluginManifestValidationError.invalidField(
                field: "services[0].id",
                reason: "Must be 2-64 lowercase alphanumeric/hyphen/underscore characters without '.' or '#'."
            )
        }

        try validateNonBlankString(service.name, field: "services[0].name", minLength: 1, maxLength: 64)

        guard !service.capabilities.isEmpty else {
            throw PluginManifestValidationError.invalidField(
                field: "services[0].capabilities",
                reason: "Must declare at least one capability."
            )
        }
        guard Set(service.capabilities).count == service.capabilities.count else {
            throw PluginManifestValidationError.invalidField(
                field: "services[0].capabilities",
                reason: "Capabilities must be unique."
            )
        }

        if let languages = service.supportedLanguages {
            guard Set(languages).count == languages.count else {
                throw PluginManifestValidationError.invalidField(
                    field: "services[0].supportedLanguages",
                    reason: "Language codes must be unique."
                )
            }
            for code in languages where code.count < 2 || code.count > 16 {
                throw PluginManifestValidationError.invalidField(
                    field: "services[0].supportedLanguages",
                    reason: "Language code '\(code)' must be between 2 and 16 characters."
                )
            }
        }
    }

    private static func validateActions(_ actions: [PluginActionDefinition]) throws {
        var seenIDs = Set<String>()
        for (index, action) in actions.enumerated() {
            guard action.id.count >= 2, action.id.count <= 64,
                  matches(action.id, pattern: actionIDPattern)
            else {
                throw PluginManifestValidationError.invalidField(
                    field: "actions[\(index)].id",
                    reason: "Invalid action identifier."
                )
            }
            guard seenIDs.insert(action.id).inserted else {
                throw PluginManifestValidationError.invalidField(
                    field: "actions[\(index)].id",
                    reason: "Duplicate action identifier '\(action.id)'."
                )
            }
            try validateNonBlankString(action.title, field: "actions[\(index)].title", minLength: 1, maxLength: 64)
            if let description = action.description, description.count > 200 {
                throw PluginManifestValidationError.invalidField(
                    field: "actions[\(index)].description",
                    reason: "Must be at most 200 characters."
                )
            }
            if let handler = action.handler {
                guard handler.count >= 1, handler.count <= 64,
                      matches(handler, pattern: jsIdentifierPattern)
                else {
                    throw PluginManifestValidationError.invalidField(
                        field: "actions[\(index)].handler",
                        reason: "Action handler must be a valid JavaScript function identifier."
                    )
                }
            }
            if let contexts = action.contexts {
                guard !contexts.isEmpty else {
                    throw PluginManifestValidationError.invalidField(
                        field: "actions[\(index)].contexts",
                        reason: "Contexts must not be empty when provided."
                    )
                }
                guard Set(contexts).count == contexts.count else {
                    throw PluginManifestValidationError.invalidField(
                        field: "actions[\(index)].contexts",
                        reason: "Action contexts must be unique."
                    )
                }
            }
            if let queryTypes = action.when?.queryType {
                for qt in queryTypes where !allowedQueryTypes.contains(qt.lowercased()) {
                    throw PluginManifestValidationError.invalidField(
                        field: "actions[\(index)].when.queryType",
                        reason: "Unsupported queryType '\(qt)'."
                    )
                }
            }
        }
    }

    private static func validatePermissions(_ permissions: PluginPermissions) throws {
        if let networkRules = permissions.network {
            for (index, rule) in networkRules.enumerated() {
                try validateNetworkRule(rule, index: index)
            }
        }

        if let clipboard = permissions.clipboard {
            try validateStringScopeList(
                clipboard,
                allowed: allowedClipboardScopes,
                field: "permissions.clipboard"
            )
        }
        if let context = permissions.context {
            try validateStringScopeList(
                context,
                allowed: allowedContextScopes,
                field: "permissions.context"
            )
        }
        if let ui = permissions.ui {
            try validateStringScopeList(
                ui,
                allowed: allowedUIScopes,
                field: "permissions.ui"
            )
        }
        if let vocabulary = permissions.vocabulary {
            try validateStringScopeList(
                vocabulary,
                allowed: allowedVocabularyScopes,
                field: "permissions.vocabulary"
            )
        }
        if let services = permissions.services {
            guard Set(services).count == services.count else {
                throw PluginManifestValidationError.invalidField(
                    field: "permissions.services",
                    reason: "Service permissions must be unique."
                )
            }
            for serviceID in services {
                let trimmed = serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("plugin."), trimmed != "*" else {
                    throw PluginManifestValidationError.invalidField(
                        field: "permissions.services",
                        reason: "Invalid or forbidden service permission '\(serviceID)'."
                    )
                }
            }
        }

        if let secrets = permissions.secrets {
            if let signing = secrets.signing, Set(signing).count != signing.count {
                throw PluginManifestValidationError.invalidField(
                    field: "permissions.secrets.signing",
                    reason: "Signing algorithms must be unique."
                )
            }
            if secrets.allowDirectRead == true {
                guard let reason = secrets.directReadReason else {
                    throw PluginManifestValidationError.invalidField(
                        field: "permissions.secrets.directReadReason",
                        reason: "Required when allowDirectRead is true."
                    )
                }
                try validateNonBlankString(
                    reason,
                    field: "permissions.secrets.directReadReason",
                    minLength: 1,
                    maxLength: 200
                )
            } else if let reason = secrets.directReadReason, reason.count > 200 {
                throw PluginManifestValidationError.invalidField(
                    field: "permissions.secrets.directReadReason",
                    reason: "Must be at most 200 characters."
                )
            }
        }
    }

    private static func validateStringScopeList(
        _ scopes: [String],
        allowed: Set<String>,
        field: String
    ) throws {
        guard Set(scopes).count == scopes.count else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Permission scopes must be unique."
            )
        }
        for scope in scopes where !allowed.contains(scope) {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Unsupported permission scope '\(scope)'."
            )
        }
    }
}

// MARK: - Network & Option Validation

extension PluginManifestValidator {
    private static func validateNetworkRule(_ rule: PluginManifestNetworkRule, index: Int) throws {
        let prefix = "permissions.network[\(index)]"
        guard rule.origin.count >= 8, rule.origin.count <= 256,
              matches(rule.origin, pattern: originPattern),
              let url = URL(string: rule.origin),
              let scheme = url.scheme?.lowercased(),
              let rawHost = url.host,
              !rawHost.isEmpty
        else {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).origin",
                reason: "Must be an exact scheme://host[:port] origin without path or trailing slash."
            )
        }

        if let port = url.port, port < 1 || port > 65535 {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).origin",
                reason: "Port \(port) is out of valid range (1-65535)."
            )
        }

        let normalizedHost = PluginNetworkRule.normalizeHost(rawHost)
        guard !PluginNetworkPolicy.isNonCanonicalIPHost(normalizedHost) else {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).origin",
                reason: "Host '\(normalizedHost)' uses a non-canonical IP representation."
            )
        }
        switch rule.scope {
        case .publicHTTPS:
            guard scheme == "https" else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "public-https scope requires an https:// origin."
                )
            }
            guard !PluginNetworkPolicy.isPrivateOrIntranetHost(normalizedHost) else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "Host '\(normalizedHost)' is loopback/intranet; declare scope 'loopback' or 'intranet'."
                )
            }
        case .loopback:
            guard PluginNetworkPolicy.isLoopbackHost(normalizedHost) else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "loopback scope requires localhost or 127.x.x.x host."
                )
            }
            if scheme == "http", url.port == nil {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "Plain HTTP loopback rules must specify an explicit port."
                )
            }
            guard let reason = rule.reason else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).reason",
                    reason: "loopback network rules require a human-readable reason."
                )
            }
            try validateNonBlankString(reason, field: "\(prefix).reason", minLength: 1, maxLength: 200)
        case .intranet:
            guard PluginNetworkPolicy.isPrivateOrIntranetHost(normalizedHost),
                  !PluginNetworkPolicy.isLoopbackHost(normalizedHost)
            else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "intranet scope requires a private LAN / .local / single-label host."
                )
            }
            if scheme == "http", url.port == nil {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).origin",
                    reason: "Plain HTTP intranet rules must specify an explicit port."
                )
            }
            guard let reason = rule.reason else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).reason",
                    reason: "intranet network rules require a human-readable reason."
                )
            }
            try validateNonBlankString(reason, field: "\(prefix).reason", minLength: 1, maxLength: 200)
        }

        if let reason = rule.reason, reason.count > 200 {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).reason",
                reason: "Must be at most 200 characters."
            )
        }

        guard !rule.methods.isEmpty, Set(rule.methods).count == rule.methods.count else {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).methods",
                reason: "Must include at least one unique HTTP method."
            )
        }
        for method in rule.methods where !allowedHTTPMethods.contains(method) {
            throw PluginManifestValidationError.invalidField(
                field: "\(prefix).methods",
                reason: "Unsupported HTTP method '\(method)'."
            )
        }

        if let paths = rule.paths {
            guard !paths.isEmpty else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).paths",
                    reason: "Paths array must not be empty when provided."
                )
            }
            for path in paths where !path.hasPrefix("/") {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).paths",
                    reason: "Path prefix '\(path)' must start with '/'."
                )
            }
        }
    }

    private static func validateOptions(_ options: [PluginOptionField]) throws {
        var seenKeys = Set<String>()
        for (index, option) in options.enumerated() {
            let prefix = "options[\(index)]"
            guard option.key.count >= 1, option.key.count <= 64,
                  matches(option.key, pattern: optionKeyPattern)
            else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).key",
                    reason: "Option key must start with a letter and contain only letters, digits, '_' or '-'."
                )
            }
            guard seenKeys.insert(option.key).inserted else {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).key",
                    reason: "Duplicate option key '\(option.key)'."
                )
            }

            try validateNonBlankString(option.title, field: "\(prefix).title", minLength: 1, maxLength: 64)
            if let description = option.description, description.count > 256 {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).description",
                    reason: "Must be at most 256 characters."
                )
            }
            if let placeholder = option.placeholder, placeholder.count > 128 {
                throw PluginManifestValidationError.invalidField(
                    field: "\(prefix).placeholder",
                    reason: "Must be at most 128 characters."
                )
            }

            switch option.type {
            case .secret:
                guard option.defaultValue == nil else {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).default",
                        reason: "Secret options must not specify a default value."
                    )
                }
            case .select:
                guard let choices = option.options, !choices.isEmpty else {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).options",
                        reason: "Select options must provide at least one choice."
                    )
                }
                var seenValues = Set<String>()
                for (choiceIndex, choice) in choices.enumerated() {
                    guard !choice.value.isEmpty, !choice.label.isEmpty else {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).options[\(choiceIndex)]",
                            reason: "Choice value and label must be non-empty."
                        )
                    }
                    guard seenValues.insert(choice.value).inserted else {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).options[\(choiceIndex)].value",
                            reason: "Duplicate choice value '\(choice.value)'."
                        )
                    }
                }
                if let defaultValue = option.defaultValue {
                    guard case let .string(str) = defaultValue, seenValues.contains(str) else {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).default",
                            reason: "Select default value must match one of the declared choice values."
                        )
                    }
                }
            case .boolean:
                if let defaultValue = option.defaultValue, defaultValue.boolValue == nil {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).default",
                        reason: "Boolean option default must be a boolean."
                    )
                }
            case .number:
                if let step = option.step, step <= 0 {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).step",
                        reason: "Number step must be greater than 0."
                    )
                }
                if let min = option.min, let max = option.max, min > max {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).min",
                        reason: "Number min must be less than or equal to max."
                    )
                }
                if let defaultValue = option.defaultValue {
                    guard case let .number(num) = defaultValue else {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).default",
                            reason: "Number option default must be a number."
                        )
                    }
                    if let min = option.min, num < min {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).default",
                            reason: "Number default must be >= min."
                        )
                    }
                    if let max = option.max, num > max {
                        throw PluginManifestValidationError.invalidField(
                            field: "\(prefix).default",
                            reason: "Number default must be <= max."
                        )
                    }
                }
            case .text, .textarea:
                if let defaultValue = option.defaultValue, defaultValue.stringValue == nil {
                    throw PluginManifestValidationError.invalidField(
                        field: "\(prefix).default",
                        reason: "Text option default must be a string."
                    )
                }
            }
        }
    }

    private static func validateNonBlankString(
        _ value: String,
        field: String,
        minLength: Int,
        maxLength: Int
    ) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minLength, value.count <= maxLength else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Must be non-empty and between \(minLength) and \(maxLength) characters."
            )
        }
    }

    private static func validateURI(_ value: String, field: String) throws {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty
        else {
            throw PluginManifestValidationError.invalidField(
                field: field,
                reason: "Must be a valid http(s) URI."
            )
        }
    }

    private static func validateRegex(
        _ value: String,
        pattern: String,
        field: String,
        reason: String
    ) throws {
        guard matches(value, pattern: pattern) else {
            throw PluginManifestValidationError.invalidField(field: field, reason: reason)
        }
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}
