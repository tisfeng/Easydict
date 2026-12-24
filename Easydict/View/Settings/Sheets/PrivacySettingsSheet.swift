//
//  PrivacySettingsSheet.swift
//  Easydict
//
//  Created by Kyle on 2023/10/30.
//  Copyright © 2023 izual. All rights reserved.
//

import Defaults
import SwiftUI

struct PrivacySettingsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Text("setting.general.privacy.statement.description")
                    .font(.body)
                    .multilineTextAlignment(.leading)
            } header: {
                Text("setting.general.privacy.statement")
            }
            Section {
                HStack {
                    Text("setting.general.privacy.crash_log")
                    Toggle("setting.general.privacy.allow_collect_crash_log", isOn: $allowCollectCrashLog)
                }
                HStack {
                    Text("setting.general.privacy.analytics")
                    Toggle("setting.general.privacy.allow_collect_analytics", isOn: $allowCollectAnalytics)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.allowCrashLog) private var allowCollectCrashLog
    @Default(.allowAnalytics) private var allowCollectAnalytics
}

#Preview {
    PrivacySettingsSheet()
}
