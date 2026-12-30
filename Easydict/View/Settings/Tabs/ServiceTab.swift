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

    @Binding var showHTTP: Bool

    var body: some View {
        // Isolate the scope picker's adaptive sizing from repeated list layout during scrolling.
        GeometryReader { _ in
            VStack(spacing: 0) {
                if visibleWindowTypes.count > 1 || server.listener != nil {
                    ServiceScopePicker(
                        scope: scope, windowTypes: visibleWindowTypes, hasHTTP: server.listener != nil
                    )
                    .padding(.horizontal, 40)
                    .padding(.vertical)

                    Divider()
                }

                serviceColumns
            }
        }
        .onReceive(serviceHasUpdatedNotification) { _ in
            viewModel.updateServices()
        }
        .onAppear {
            viewModel.syncVisibleWindowTypes(visibleWindowTypes)
        }
        .onChange(of: server.listener) { _, listener in
            if listener == nil { showHTTP = false }
        }
        .onChange(of: locale) {
            viewModel.refreshServiceNames()
        }
        .onChange(of: visibleWindowTypes) { _, newValue in
            viewModel.syncVisibleWindowTypes(newValue)
        }
    }

    // MARK: Private

    @Environment(\.locale) private var locale
    @ObservedObject private var server = VaporServer.shared
    @State private var httpService: QueryService?
    @StateObject private var viewModel: ServiceTabViewModel = .init()

    @Default(.hideMainWindow) private var hideMainWindow
    @Default(.mouseSelectTranslateWindowType) private var mouseSelectTranslateWindowType
    @Default(.shortcutSelectTranslateWindowType) private var shortcutSelectTranslateWindowType

    private let serviceHasUpdatedNotification = NotificationCenter.default
        .publisher(for: .serviceHasUpdated)
        .receive(on: DispatchQueue.main)

    private var httpAddress: String? { showHTTP ? server.listener?.address : nil }

    private var scope: Binding<ServiceScope> {
        Binding(
            get: { httpAddress == nil ? .window(viewModel.windowType) : .http },
            set: { value in
                // The segmented picker can write its binding during a SwiftUI update.
                DispatchQueue.main.async {
                    showHTTP = value == .http && server.listener != nil
                    if case let .window(type) = value { viewModel.selectWindow(type) }
                }
            }
        )
    }

    private var visibleWindowTypes: [QueryWindowType] {
        ServiceTabViewModel.visibleWindowTypes(
            hideMainWindow: hideMainWindow,
            mouseWindowType: mouseSelectTranslateWindowType,
            shortcutWindowType: shortcutSelectTranslateWindowType
        )
    }

    private var serviceColumns: some View {
        ZStack {
            ServicePaneHost(isActive: httpAddress == nil) {
                WindowServicePane()
                    .environmentObject(viewModel)
            }

            if let listener = server.listener {
                ServicePaneHost(isActive: showHTTP) {
                    HTTPServicePane(address: listener.address, selection: $httpService)
                }
                // Recreate the HTTP root only when its immutable listener address changes.
                .id(listener.address)
            }
        }
        .padding(.leading, 40)
        .padding(.trailing, 20)
    }
}

// MARK: - WindowServicePane

private struct WindowServicePane: View {
    // MARK: Internal

    var body: some View {
        ServiceColumns {
            windowList
        } detail: {
            if let service = viewModel.selectedService {
                ServiceDetailView(service: service)
            } else if viewModel.windowType == .screenshotOverlay {
                ScreenshotOverlayConfigView()
            } else {
                WindowConfigurationView(windowType: viewModel.windowType)
            }
        }
    }

    // MARK: Private

    @EnvironmentObject private var viewModel: ServiceTabViewModel

    private var serviceSelection: Set<ServiceTabSelection> {
        viewModel.selectedItems.filter {
            if case .service = $0 { return true }
            return false
        }
    }

    private var windowList: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                WindowConfigurationRow(
                    windowType: viewModel.windowType,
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
            }
            .borderedCard()

            ServiceListControls(
                canRemove: viewModel.canRemoveSelectedServices,
                availableItems: { viewModel.availableServiceItems },
                addServices: viewModel.addServices,
                removeAction: viewModel.removeSelectedServices
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - ScreenshotOverlayConfigView

/// Explains how the dedicated screenshot overlay service scope is applied.
private struct ScreenshotOverlayConfigView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("setting.service.screenshot_overlay")
                .font(.title3.weight(.semibold))

            Text("setting.service.screenshot_overlay_desc")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - HTTPServicePane

private struct HTTPServicePane: View {
    let address: String

    @Binding var selection: QueryService?

    var body: some View {
        ServiceColumns {
            HTTPServiceList(selection: $selection)
        } detail: {
            if let selection {
                ServiceDetailView(service: selection, httpAddress: address)
            } else {
                HTTPAccessNotice()
            }
        }
    }
}

// MARK: - ServiceColumns

private struct ServiceColumns<Sidebar: View, Detail: View>: View {
    @ViewBuilder let sidebar: Sidebar
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 12) { sidebar }
                .frame(width: 272)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 20)

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - EnvironmentValues

extension EnvironmentValues {
    /// Only sensitive fields and validation tasks need to react to a hidden pane.
    @Entry var servicePaneDidHide: AnyPublisher<(), Never> = Empty().eraseToAnyPublisher()
}

// MARK: - ServicePaneHost

/// Keep each pane mounted in its own responder tree. Its model and bindings drive updates
/// independently, so changing scope never has to replace the root or disable every control.
private struct ServicePaneHost<Content: View>: View {
    // MARK: Internal

    let isActive: Bool
    @ViewBuilder let content: Content

    var body: some View {
        Pane(isActive: isActive) {
            content
                .environment(\.servicePaneDidHide, didHide.eraseToAnyPublisher())
                .appLanguage()
        }
        .onChange(of: isActive) { _, active in
            if !active { didHide.send() }
        }
    }

    // MARK: Private

    private struct Pane<Root: View>: NSViewRepresentable {
        let isActive: Bool
        @ViewBuilder let root: Root

        func makeNSView(context: Context) -> NSView {
            // Keep the inner layout independent of the outer SwiftUI layout proposals.
            let container = NSView()
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            container.isHidden = !isActive
            return container
        }

        func updateNSView(_ container: NSView, context: Context) {
            container.isHidden = !isActive
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
            proposal.replacingUnspecifiedDimensions()
        }
    }

    @State private var didHide = PassthroughSubject<(), Never>()
}

// MARK: - WindowConfigurationRow

private struct WindowConfigurationRow: View {
    // MARK: Internal

    let windowType: QueryWindowType
    let isSelected: Bool
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemSymbol: .macwindow)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 22, height: 22)

                Group {
                    if windowType == .screenshotOverlay {
                        Text("setting.service.screenshot_overlay")
                    } else {
                        Text("setting.service.window_configuration")
                    }
                }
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

// MARK: - ServiceScope

private enum ServiceScope: Hashable {
    case window(QueryWindowType)
    case http
}

// MARK: - ServiceScopePicker

private struct ServiceScopePicker: View {
    // MARK: Internal

    @Binding var scope: ServiceScope

    let windowTypes: [QueryWindowType]
    let hasHTTP: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            picker.pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
            picker.pickerStyle(.menu)
        }
    }

    // MARK: Private

    private var picker: some View {
        Picker(selection: $scope) {
            ForEach(windowTypes, id: \.rawValue) { windowType in
                Text(windowType.localizedStringResource)
                    .tag(ServiceScope.window(windowType))
            }
            if hasHTTP {
                Text(verbatim: "HTTP").tag(ServiceScope.http)
            }
        } label: {
            Text("setting.tab.service")
        }
        .labelsHidden()
    }
}
