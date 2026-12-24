//
//  ServiceDetailView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

// MARK: - ServiceDetailView

struct ServiceDetailView: View {
    let service: QueryService
    var httpAddress: String?

    var body: some View {
        let configuration = service.configurationListItems() as? (any View)
        if configuration != nil || httpAddress != nil {
            Form {
                if let httpAddress {
                    HTTPRequestSection(service: service, address: httpAddress)
                }
                if let configuration {
                    AnyView(configuration)
                }
            }
            .formStyle(.grouped)
            .id(service.serviceTypeWithUniqueIdentifier())
        } else {
            Text("setting.service.detail.no_configuration \(service.name())")
        }
    }
}
