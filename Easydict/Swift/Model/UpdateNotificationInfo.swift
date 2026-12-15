//
//  UpdateNotificationInfo.swift
//  Easydict
//
//  Created by tisfeng on 2024/10/25.
//  Copyright © 2024 izual. All rights reserved.
//

import Foundation

// MARK: - UpdateNotificationInfo

public class UpdateNotificationInfo: NSObject {
    // MARK: Lifecycle

    init(windowType: QueryWindowType, serviceType: ServiceType? = nil, autoQuery: Bool? = false) {
        self.windowType = windowType
        self.serviceType = serviceType
        self.autoQuery = autoQuery
    }

    // MARK: Internal

    let windowType: QueryWindowType
    let serviceType: ServiceType?
    let autoQuery: Bool?
}
