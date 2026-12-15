//
//  QueryServiceRecord.swift
//  Easydict
//
//  Created by tisfeng on 2023/12/13.
//  Copyright © 2023 izual. All rights reserved.
//

import Foundation

public class QueryServiceRecord: NSObject {
    // MARK: Lifecycle

    public override init() {}

    init(serviceType: ServiceType = .apple, queryCount: Int = 0, queryCharacterCount: Int = 0) {
        self.serviceType = serviceType
        self.queryCount = queryCount
        self.queryCharacterCount = queryCharacterCount
    }

    // MARK: Internal

    var serviceType: ServiceType = .apple
    var queryCount = 0
    var queryCharacterCount = 0
}
