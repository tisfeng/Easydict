//
//  StreamSubscriptions.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

final class StreamSubscriptions {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    static let shared = StreamSubscriptions()

    /// Rebuilds configuration observers for stream services used by any window.
    ///
    /// Service membership is window-scoped, but stream configuration is shared
    /// by service identifier. Observe the window union once per exact identifier
    /// so Fixed- or Mini-only services stay synchronized without duplicate events.
    func reload() {
        logInfo("Reload stream subscriptions")

        for service in services {
            service.cancelSubscribers()
        }
        let storage = ServiceStore.shared
        let serviceEntries = [QueryWindowType.main, .fixed, .mini]
            .flatMap { windowType in
                storage.allServiceTypes(windowType).map {
                    (typeId: $0, windowType: windowType)
                }
            }
        var seenTypeIds = Set<String>()
        services = serviceEntries.compactMap { entry in
            guard seenTypeIds.insert(entry.typeId).inserted,
                  QueryServiceFactory.shared.isStreamService(typeIdIfHave: entry.typeId)
            else {
                return nil
            }
            return storage.service(entry.typeId, windowType: entry.windowType) as? StreamService
        }
        for service in services {
            service.setupSubscribers()
        }
    }

    // MARK: Private

    // Retain subscribers for the app lifetime, even when no window owns their service.
    private var services: [StreamService] = []
}
