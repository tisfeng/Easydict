//
//  Defaults+Serialization.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - QueryTextType + Defaults.Serializable

extension QueryTextType: Defaults.Serializable {
    public static let bridge = Bridge()

    public struct Bridge: Defaults.Bridge {
        public typealias Value = QueryTextType

        public typealias Serializable = String

        public func serialize(_ value: QueryTextType?) -> String? {
            guard let value else { return "7" }
            return "\(value.rawValue)"
        }

        public func deserialize(_ object: String?) -> QueryTextType? {
            guard let object else { return nil }
            return QueryTextType(rawValue: UInt(object) ?? 7)
        }
    }
}

// MARK: - CGRect + Defaults.Serializable

extension CGRect: Defaults.Serializable {
    public static var bridge: Bridge = .init()

    public struct Bridge: Defaults.Bridge {
        public typealias Value = CGRect

        public typealias Serializable = String

        public func serialize(_ value: CGRect?) -> String? {
            let value = value ?? .zero
            return NSStringFromRect(value)
        }

        public func deserialize(_ object: String?) -> CGRect? {
            guard let object else { return nil }
            return NSRectFromString(object)
        }
    }
}
