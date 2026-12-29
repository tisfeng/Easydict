//
//  ServiceTab.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/6.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import Defaults
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - ServiceTab

struct ServiceTab: View {
    // MARK: Internal

    var body: some View {
        VStack(spacing: 0) {
            if visibleWindowTypes.count > 1 {
                WindowTypePicker(
                    windowType: $viewModel.windowType,
                    windowTypes: visibleWindowTypes
                )
                .fixedSize()
                .padding(.vertical)

                Divider()
            }

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 0) {
                        WindowConfigurationRow(
                            isSelected: viewModel.selectedItems.contains(.windowConfiguration)
                        ) {
                            viewModel.selectItems([.windowConfiguration])
                        }

                        Divider()

                        List(
                            selection: Binding(
                                get: { serviceSelection },
                                set: { newSelection in
                                    guard newSelection != serviceSelection else { return }
                                    viewModel.scheduleSelectionUpdate(newSelection)
                                }
                            )
                        ) {
                            ServiceItems()
                        }
                        .listStyle(.plain)
                        .scrollIndicators(.never)
                        .onReceive(serviceHasUpdatedNotification) { _ in
                            viewModel.updateServices()
                        }
                    }
                    .borderedCard()

                    ServiceListControls()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 272)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 20)

                ServiceDetailView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.leading, 40)
            .padding(.trailing, 20)
        }
        .environmentObject(viewModel)
        .onChange(of: context.miniRequestID, initial: true) {
            // Returning to this tab must not replay a request after a manual window selection.
            let isNewRequest = context.miniRequestID != handledMiniRequestID
            handledMiniRequestID = context.miniRequestID
            viewModel.syncVisibleWindowTypes(
                visibleWindowTypes,
                selectMini: isNewRequest && context.openedFromMini && hideMainWindow
                    && mouseSelectTranslateWindowType == .fixed && shortcutSelectTranslateWindowType == .fixed
            )
        }
        .onChange(of: locale) {
            viewModel.refreshServiceNames()
        }
        .onChange(of: visibleWindowTypes) { _, newValue in
            viewModel.syncVisibleWindowTypes(newValue)
        }
        .onChange(of: viewModel.windowType) {
            viewModel.handleWindowTypeChange()
        }
    }

    // MARK: Private

    @Environment(\.locale) private var locale
    @StateObject private var viewModel: ServiceTabViewModel = .init()

    @State private var handledMiniRequestID: UUID?

    private let context = ServiceSettingsContext.shared

    @Default(.hideMainWindow) private var hideMainWindow
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType

    private let serviceHasUpdatedNotification = NotificationCenter.default
        .publisher(for: .serviceHasUpdated)
        .receive(on: DispatchQueue.main)

    private var serviceSelection: Set<ServiceTabSelection> {
        viewModel.selectedItems.filter {
            if case .service = $0 { return true }
            return false
        }
    }

    private var visibleWindowTypes: [QueryWindowType] {
        ServiceTabViewModel.visibleWindowTypes(
            hideMainWindow: hideMainWindow,
            mouseWindowType: mouseSelectTranslateWindowType,
            shortcutWindowType: shortcutSelectTranslateWindowType,
            openedFromMini: context.openedFromMini
        )
    }
}

// MARK: - WindowConfigurationRow

private struct WindowConfigurationRow: View {
    // MARK: Internal

    let isSelected: Bool
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemSymbol: .macwindow)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)

                Text("setting.service.window_configuration")
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(6)
        .onHover { isHovering = $0 }
    }

    // MARK: Private

    @State private var isHovering = false

    private var backgroundColor: Color {
        if isSelected {
            return Color.accentColor.opacity(0.14)
        }
        return isHovering ? Color.primary.opacity(0.05) : .clear
    }
}

// MARK: - WindowTypePicker

private struct WindowTypePicker: View {
    @Binding var windowType: QueryWindowType

    let windowTypes: [QueryWindowType]

    var body: some View {
        Picker(selection: $windowType) {
            ForEach(windowTypes, id: \.rawValue) { windowType in
                Text(windowType.localizedStringResource)
                    .tag(windowType)
            }
        } label: {
            EmptyView()
        }
        .labelsHidden()
        .pickerStyle(.segmented)
    }
}
