//
//  StreamSubscriptions.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

@MainActor
final class StreamSubscriptions {
    // MARK: Lifecycle

    init(serviceStore: ServiceStore = .shared) {
        self.serviceStore = serviceStore
    }

    // MARK: Internal

    static let shared = StreamSubscriptions()

    private(set) var httpOnlyServices: [ServiceType: CLIService] = [:]

    var httpCLIServiceTypes: Set<ServiceType> = [] {
        didSet { updateHTTPSubscriptions() }
    }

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
        let serviceEntries = [QueryWindowType.main, .fixed, .mini]
            .flatMap { windowType in
                serviceStore.allServiceTypes(windowType).map {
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
            return serviceStore.service(entry.typeId, windowType: entry.windowType) as? StreamService
        }
        updateHTTPSubscriptions()
        for service in services {
            service.setupSubscribers()
        }
    }

    // MARK: Private

    private let serviceStore: ServiceStore

    // Retain one observer per window service identifier.
    private var services: [StreamService] = []

    /// Even disabled window entries already observe their shared CLI preferences.
    private func updateHTTPSubscriptions() {
        let missing = httpCLIServiceTypes.subtracting(services.map { $0.serviceType() })
        for type in httpOnlyServices.keys where !missing.contains(type) {
            httpOnlyServices.removeValue(forKey: type)?.cancelSubscribers()
        }
        for type in missing where httpOnlyServices[type] == nil {
            guard let cli = QueryServiceFactory.shared.service(withTypeId: type.rawValue) as? CLIService
            else { continue }
            cli.windowType = .none
            cli.setupSubscribers()
            httpOnlyServices[type] = cli
        }
    }
}
