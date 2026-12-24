//
//  MDictResourceCache.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Per-dictionary LRU. The owning dictionary serializes access under its lookup lock.
struct MDictResourceCache {
    // MARK: Lifecycle

    init(byteLimit: Int, entryLimit: Int) {
        self.byteLimit = byteLimit
        self.entryLimit = entryLimit
    }

    // MARK: Internal

    /// Lookup and recency are separate so a rejected data URI does not count as a hit.
    subscript(key: String) -> String? { entries[key] }

    mutating func insert(_ value: String, for key: String) {
        let bytes = value.utf8.count
        guard bytes <= entryLimit else { return }
        if let previous = entries.updateValue(value, forKey: key) {
            byteCount -= previous.utf8.count
        }
        byteCount += bytes
        touch(key)
        while byteCount > byteLimit, let oldest = order.first {
            order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                byteCount -= removed.utf8.count
            }
        }
    }

    mutating func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    // MARK: Private

    private let byteLimit: Int
    private let entryLimit: Int
    private var entries: [String: String] = [:]
    private var order: [String] = []
    private var byteCount = 0
}
