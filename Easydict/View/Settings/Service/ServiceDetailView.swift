//
//  ServiceDetailView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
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
            // Grouped forms paint later rows over overlays attached to an earlier row.
            .overlayPreferenceValue(ServiceRowDragPreview.self) { preview in
                preview?.allowsHitTesting(false)
            }
            .id(service.serviceTypeWithUniqueIdentifier())
        } else {
            Text("setting.service.detail.no_configuration \(service.name())")
        }
    }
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

// MARK: - UnavailablePluginDetailView

struct UnavailablePluginDetailView: View {
    // MARK: Internal

    let item: ServiceListItem

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemSymbol: .puzzlepieceExtension)
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(verbatim: item.name)
                                .font(.headline)
                            PluginBadge(titleKey: "plugin.unavailable.badge", tint: .orange)
                        }

                        Text("plugin.unavailable.detail \(item.type.pluginID ?? item.id)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)

                HStack {
                    Button("plugin.manager.open_button") {
                        isShowingPluginManager = true
                    }

                    Spacer()

                    if viewModel.canRemoveSelectedServices {
                        Button("plugin.unavailable.remove_from_window", role: .destructive) {
                            viewModel.removeSelectedServices()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isShowingPluginManager) {
            PluginManagerView()
                .environment(\.locale, locale)
        }
    }

    // MARK: Private

    @State private var isShowingPluginManager = false
    @Environment(\.locale) private var locale
    @EnvironmentObject private var viewModel: ServiceTabViewModel
}
