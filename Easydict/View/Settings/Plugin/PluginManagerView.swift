//
//  PluginManagerView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Combine
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - PluginManagerView

/// Manages installed plugins and browses the in-app plugin marketplace.
struct PluginManagerView: View {
    // MARK: Lifecycle

    init(
        pluginManager: PluginManager = .shared,
        marketplaceService: PluginMarketplaceService = .shared
    ) {
        self.pluginManager = pluginManager
        self.marketplaceService = marketplaceService
    }

    // MARK: Internal

    var body: some View {
        let clampedSize = clampedSheetSize

        VStack(spacing: 0) {
            headerBar

            Divider()

            if disableAllPlugins {
                allDisabledBanner
                Divider()
            }

            switch selectedTab {
            case .installed:
                installedTabContent
            case .marketplace:
                PluginMarketplaceView(
                    installedPlugins: plugins,
                    marketplaceService: marketplaceService,
                    onReadyToInstall: { packageURL, isVerified in
                        pendingInstall = InstallRequest(
                            url: packageURL,
                            isMarketplaceVerified: isVerified,
                            linkDevelopmentFolder: false,
                            cleanupTempDirectory: packageURL.deletingLastPathComponent()
                        )
                    },
                    onInstallLocalFile: {
                        pickAndInstallLocalPlugin()
                    }
                )
            }

            Divider()

            footerBar
        }
        .frame(
            minWidth: min(700, clampedSize.width),
            idealWidth: clampedSize.width,
            minHeight: min(500, clampedSize.height),
            idealHeight: clampedSize.height
        )
        .onExitCommand {
            dismiss()
        }
        .onAppear {
            reloadPlugins()
        }
        .onReceive(Self.pluginsDidChangePublisher) { _ in
            reloadPlugins()
        }
        .sheet(item: $pendingInstall, onDismiss: {
            cleanupTempInstallIfNeeded()
            reloadPlugins()
        }) { request in
            PluginInstallView(
                sourceURL: request.url,
                pluginManager: pluginManager,
                isMarketplaceVerified: request.isMarketplaceVerified,
                linkDevelopmentFolder: request.linkDevelopmentFolder,
                onInstalled: { _ in
                    reloadPlugins()
                }
            )
            .environment(\.locale, locale)
        }
        .sheet(item: $configuringPluginRecord, onDismiss: {
            reloadPlugins()
        }) { record in
            VStack(spacing: 0) {
                Form {
                    PluginOptionsView(pluginID: record.id, pluginManager: pluginManager)
                }
                .formStyle(.grouped)

                Divider()

                HStack {
                    Spacer()
                    Button("setting.sheet.done") {
                        configuringPluginRecord = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(minWidth: 500, idealWidth: 540, minHeight: 360, idealHeight: 460)
            .environment(\.locale, locale)
        }
        .onChange(of: pendingInstall?.id) { _, _ in
            if let tempDir = pendingInstall?.cleanupTempDirectory {
                activeTempCleanupDirectory = tempDir
            }
        }
        .alert(
            "plugin.manager.action.uninstall",
            isPresented: Binding(
                get: { uninstallRequest != nil },
                set: { if !$0 { uninstallRequest = nil } }
            ),
            presenting: uninstallRequest
        ) { request in
            if request.purgeData {
                Button("plugin.manager.action.uninstall_delete_data", role: .destructive) {
                    performAction {
                        try pluginManager.uninstallPlugin(pluginID: request.record.id, purgeData: true)
                    }
                    uninstallRequest = nil
                }
            } else {
                Button("plugin.manager.uninstall.keep_data", role: .destructive) {
                    performAction {
                        try pluginManager.uninstallPlugin(pluginID: request.record.id, purgeData: false)
                    }
                    uninstallRequest = nil
                }
            }
            Button("common.cancel", role: .cancel) {
                uninstallRequest = nil
            }
        } message: { request in
            if request.purgeData {
                Text("plugin.manager.uninstall.confirm_purge.message \(request.record.manifest.name)")
            } else {
                Text("plugin.manager.uninstall.confirm.message \(request.record.manifest.name)")
            }
        }
        .alert(
            "plugin.manager.title",
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )
        ) {
            Button("common.ok") {
                alertMessage = nil
            }
        } message: {
            Text(verbatim: alertMessage ?? "")
        }
    }

    // MARK: Private

    private enum ManagerTab: String, CaseIterable, Identifiable {
        case installed
        case marketplace

        // MARK: Internal

        var id: String { rawValue }
    }

    private struct InstallRequest: Identifiable {
        let id = UUID()
        let url: URL
        let isMarketplaceVerified: Bool
        let linkDevelopmentFolder: Bool
        let cleanupTempDirectory: URL?
    }

    private struct UninstallRequest {
        let record: PluginRecord
        let purgeData: Bool
    }

    private static let pluginsDidChangePublisher = NotificationCenter.default
        .publisher(for: .pluginsDidChange)
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var selectedTab: ManagerTab = .installed
    @State private var plugins: [PluginRecord] = []
    @State private var disableAllPlugins = false
    @State private var pendingInstall: InstallRequest?
    @State private var activeTempCleanupDirectory: URL?
    @State private var uninstallRequest: UninstallRequest?
    @State private var configuringPluginRecord: PluginRecord?
    @State private var alertMessage: String?

    private let pluginManager: PluginManager
    private let marketplaceService: PluginMarketplaceService

    private var clampedSheetSize: CGSize {
        let visibleFrame = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame
        let maxWidth = visibleFrame.map { max(480, $0.width - 80) } ?? 740
        let maxHeight = visibleFrame.map { max(380, floor($0.height * 0.80)) } ?? 540
        return CGSize(width: min(740, maxWidth), height: min(540, maxHeight))
    }

    private var headerBar: some View {
        VStack(spacing: 10) {
            Text("plugin.manager.title")
                .font(.headline)

            Picker(selection: $selectedTab) {
                Text("service.cli.installed")
                    .tag(ManagerTab.installed)
                Text("plugin.manager.tab.marketplace")
                    .tag(ManagerTab.marketplace)
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var allDisabledBanner: some View {
        HStack(spacing: 8) {
            Image(systemSymbol: .exclamationmarkTriangleFill)
                .foregroundStyle(.orange)
            Text("plugin.manager.all_disabled.banner")
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }

    @ViewBuilder
    private var installedTabContent: some View {
        if plugins.isEmpty {
            emptyStateView
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(plugins) { record in
                        PluginManagerRow(
                            record: record,
                            pluginManager: pluginManager,
                            disableAllPlugins: disableAllPlugins,
                            onToggleEnabled: { enabled in
                                performAction {
                                    try pluginManager.setEnabledSyncingServiceStore(
                                        enabled,
                                        pluginID: record.id,
                                        serviceStore: .shared
                                    )
                                    for windowType in [QueryWindowType.mini, .fixed, .main] {
                                        NotificationCenter.default.postServiceUpdateNotification(windowType: windowType)
                                    }
                                }
                            },
                            onConfigure: (record.manifest.options?.isEmpty == false)
                                ? { configuringPluginRecord = record }
                                : nil,
                            onReload: {
                                performAction {
                                    try pluginManager.reloadPlugin(pluginID: record.id)
                                }
                            },
                            onUpdate: {
                                pickAndInstallLocalPlugin()
                            },
                            onViewLog: {
                                openLog(for: record)
                            },
                            onRevealInFinder: { path in
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            },
                            onUninstall: { purgeData in
                                uninstallRequest = UninstallRequest(record: record, purgeData: purgeData)
                            }
                        )
                    }
                }
                .padding(16)
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemSymbol: .puzzlepieceExtension)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)

            Text("plugin.manager.empty.title")
                .font(.headline)

            Text("plugin.manager.empty.description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Button("plugin.manager.empty.browse_marketplace") {
                selectedTab = .marketplace
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("plugin.manager.action.install") {
                pickAndInstallLocalPlugin()
            }

            Menu("plugin.manager.developer.menu") {
                Button("plugin.manager.developer.link_dev_folder") {
                    if let url = PluginFilePicker.pickDevelopmentFolder() {
                        pendingInstall = InstallRequest(
                            url: url,
                            isMarketplaceVerified: false,
                            linkDevelopmentFolder: true,
                            cleanupTempDirectory: nil
                        )
                    }
                }

                Divider()

                Toggle(
                    "plugin.manager.action.disable_all",
                    isOn: Binding(
                        get: { disableAllPlugins },
                        set: { newValue in
                            performAction {
                                try pluginManager.setDisableAllPlugins(newValue)
                            }
                        }
                    )
                )
            }
            .fixedSize()

            Spacer()

            Button("setting.sheet.done") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func pickAndInstallLocalPlugin() {
        if let url = PluginFilePicker.pickPackageOrFolder() {
            pendingInstall = InstallRequest(
                url: url,
                isMarketplaceVerified: false,
                linkDevelopmentFolder: false,
                cleanupTempDirectory: nil
            )
        }
    }

    private func cleanupTempInstallIfNeeded() {
        guard let tempDir = activeTempCleanupDirectory else { return }
        activeTempCleanupDirectory = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func reloadPlugins() {
        plugins = pluginManager.installedPlugins
        disableAllPlugins = pluginManager.disableAllPlugins
    }

    private func performAction(_ action: () throws -> ()) {
        do {
            try action()
            reloadPlugins()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func openLog(for record: PluginRecord) {
        let logURL = AppPathManager.current.pluginLogFileURL(for: record.id)
        if FileManager.default.fileExists(atPath: logURL.path) {
            NSWorkspace.shared.open(logURL)
        } else {
            alertMessage = I18nHelper.localizedString("plugin.manager.log.empty")
        }
    }
}

// MARK: - PluginManagerRow

private struct PluginManagerRow: View {
    // MARK: Internal

    let record: PluginRecord
    let pluginManager: PluginManager
    let disableAllPlugins: Bool
    let onToggleEnabled: (Bool) -> ()
    let onConfigure: (() -> ())?
    let onReload: () -> ()
    let onUpdate: () -> ()
    let onViewLog: () -> ()
    let onRevealInFinder: (String) -> ()
    let onUninstall: (Bool) -> ()

    var body: some View {
        HStack(spacing: 14) {
            ServiceIconView(
                icon: pluginManager.serviceIcon(for: record.id),
                iconSize: 28,
                containerSize: 36
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: record.manifest.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    Text(verbatim: "v\(record.manifest.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    statusBadge

                    if record.isDevelopmentFolder {
                        PluginBadge(titleKey: "plugin.status.dev_folder", tint: .purple)
                    }

                    PluginCapabilityBadges(manifest: record.manifest)
                }

                if let description = record.manifest.description, !description.isEmpty {
                    Text(verbatim: description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let author = record.manifest.author {
                    Text(verbatim: author.name)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 12) {
                Toggle(
                    isOn: Binding(
                        get: { record.enabled && !disableAllPlugins && isCompatible },
                        set: { onToggleEnabled($0) }
                    )
                ) {
                    EmptyView()
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(disableAllPlugins || !isCompatible)

                Menu {
                    if let onConfigure {
                        Button("plugin.manager.action.configure") {
                            onConfigure()
                        }
                        Divider()
                    }

                    Button("plugin.manager.action.reload") {
                        onReload()
                    }

                    Button("plugin.manager.action.update") {
                        onUpdate()
                    }

                    Button("plugin.manager.action.view_log") {
                        onViewLog()
                    }

                    if case let .developmentFolder(path) = record.sourceKind {
                        Button("plugin.manager.action.reveal_in_finder") {
                            onRevealInFinder(path)
                        }
                    }

                    Divider()

                    Button("plugin.manager.action.uninstall", role: .destructive) {
                        onUninstall(false)
                    }

                    Button("plugin.manager.action.uninstall_delete_data", role: .destructive) {
                        onUninstall(true)
                    }
                } label: {
                    Image(systemSymbol: .ellipsisCircle)
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("plugin.manager.action.more")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    // MARK: Private

    private var isCompatible: Bool {
        PluginCompatibility.isCompatible(record.manifest)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if !isCompatible {
            PluginBadge(titleKey: "plugin.status.incompatible", tint: .red)
        } else if disableAllPlugins || !record.enabled {
            PluginBadge(titleKey: "setting.sheet.disabled", tint: .secondary)
        } else {
            PluginBadge(titleKey: "setting.sheet.enabled", tint: .green)
        }
    }
}
