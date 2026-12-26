//
//  AIToolService.swift
//  Easydict
//
//  Created by Jerry on 2024-07-12.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

/// A class used for AI Tools such as summary and polishing
class AIToolService: BuiltInAIService {
    // MARK: Public

    public override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .builtIn
    }

    // MARK: Internal

    override var serviceUsageStatusKey: Defaults.Key<ServiceUsageStatus> {
        serviceDefaultsKey(.serviceUsageStatus, defaultValue: .alwaysOff)
    }
}
