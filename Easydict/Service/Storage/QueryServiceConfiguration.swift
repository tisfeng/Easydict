//
//  QueryServiceConfiguration.swift
//  Easydict
//
//  Created by tisfeng on 2022/11/22.
//

import Foundation

// MARK: - QueryServiceConfiguration

/// Stores persisted metadata for a query service, such as enablement and target window type.
final class QueryServiceConfiguration: Codable {
    // MARK: Lifecycle

    /// Creates a new service info instance.
    init(
        uuid: String = "",
        type: ServiceType,
        enabled: Bool = true,
        enabledQuery: Bool = true,
        windowType: QueryWindowType = .main
    ) {
        self.uuid = uuid
        self.type = type
        self.enabled = enabled
        self.enabledQuery = enabledQuery
        self.windowType = windowType
    }

    /// Decodes a service info instance from persisted data.
    /// - Parameter decoder: Decoder providing stored values.
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedType = try container.decodeIfPresent(String.self, forKey: .type) ?? ServiceType.appleDictionary
            .rawValue
        let decodedUUID = try container.decodeIfPresent(String.self, forKey: .uuid) ?? ""
        let windowTypeValue = try container.decodeIfPresent(Int.self, forKey: .windowType) ?? QueryWindowType.main
            .rawValue

        self.uuid = decodedUUID
        self.type = ServiceType(rawValue: decodedType)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.enabledQuery = try container.decodeIfPresent(Bool.self, forKey: .enabledQuery) ?? true
        self.windowType = QueryWindowType(rawValue: windowTypeValue) ?? .main
    }

    // MARK: Internal

    /// Identifier for distinguishing duplicated services.
    var uuid: String

    /// Service type identifier (may include legacy `#uuid` suffix in stored data).
    var type: ServiceType

    /// Whether the service is enabled on the settings page.
    var enabled: Bool

    /// Whether the service is allowed to execute queries.
    var enabledQuery: Bool

    /// Target window type for this service instance.
    var windowType: QueryWindowType

    /// Builds a service info from a concrete query service.
    /// - Parameter service: Source query service.
    /// - Returns: Populated service info instance.
    static func serviceInfo(with service: QueryService) -> QueryServiceConfiguration {
        QueryServiceConfiguration(
            uuid: service.uuid,
            type: service.serviceType(),
            enabled: service.enabled,
            enabledQuery: service.enabledQuery,
            windowType: service.windowType
        )
    }

    /// Encodes the service info for persistence.
    /// - Parameter encoder: Encoder used for serialization.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(type.rawValue, forKey: .type)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(enabledQuery, forKey: .enabledQuery)
        try container.encode(windowType.rawValue, forKey: .windowType)
    }

    // MARK: Private

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case uuid
        case type
        case enabled
        case enabledQuery
        case windowType
    }
}

// MARK: - Stored service records

extension QueryServiceConfiguration {
    /// MJExtension records can contain values that the typed decoder rejects.
    static func decodeLegacy(
        from data: Data,
        fallbackType: ServiceType,
        serviceId: String,
        windowType: QueryWindowType
    )
        -> QueryServiceConfiguration? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return QueryServiceConfiguration(
            uuid: json["uuid"] as? String ?? serviceId,
            type: ServiceType(rawValue: json["type"] as? String ?? fallbackType.rawValue),
            enabled: json["enabled"] as? Bool ?? true,
            enabledQuery: json["enabledQuery"] as? Bool ?? true,
            windowType: windowType
        )
    }

    /// Window scope comes from the storage key, including for legacy records.
    func normalized(serviceId: String, windowType: QueryWindowType) -> QueryServiceConfiguration {
        QueryServiceConfiguration(
            uuid: uuid.isEmpty ? serviceId : uuid,
            type: ServiceIdentifier(type.rawValue).serviceType,
            enabled: enabled,
            enabledQuery: enabledQuery,
            windowType: windowType
        )
    }
}
