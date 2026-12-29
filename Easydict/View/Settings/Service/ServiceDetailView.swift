//
//  ServiceDetailView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

// MARK: - ServiceDetailView

struct ServiceDetailView: View {
    // MARK: Internal

    var body: some View {
        Group {
            if let service = viewModel.selectedService {
                if let view = service.configurationListItems() as? (any View) {
                    Form {
                        AnyView(view)
                    }
                    .formStyle(.grouped)
                    // Grouped forms paint later rows over overlays attached to an earlier row.
                    .overlayPreferenceValue(ServiceRowDragPreview.self) { preview in
                        preview?.allowsHitTesting(false)
                    }
                    .id(service.serviceTypeWithUniqueIdentifier())
                } else {
                    VStack {
                        Spacer()

                        Text("setting.service.detail.no_configuration \(service.name())")

                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                WindowConfigurationView(windowType: viewModel.windowType)
            }
        }
    }

    // MARK: Private

    @EnvironmentObject private var viewModel: ServiceTabViewModel
}

// MARK: - ServiceRowDragPreview

struct ServiceRowDragPreview: View, PreferenceKey {
    static let defaultValue: Self? = nil

    let startFrame: CGRect
    let translation: CGSize
    let row: AnyView

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let frame = startFrame.offsetBy(dx: -origin.x, dy: -origin.y)
            row
                .frame(width: frame.width, height: frame.height)
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                .opacity(0.85)
                .position(x: frame.midX + translation.width, y: frame.midY + translation.height)
        }
    }

    static func reduce(value: inout Self?, nextValue: () -> Self?) {
        value = nextValue() ?? value
    }
}
