//
//  PluginInstallView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - PluginInstallView

/// Pre-installation confirmation sheet displaying plugin identity, unverified developer notice,
/// explicit Phase 1–3 permissions (network, secrets, storage, clipboard, context, UI, built-in services,
/// vocabulary, actions), and required opt-in approvals for
/// high-risk permissions.
struct PluginInstallView: View {
    // MARK: Lifecycle

    init(
        sourceURL: URL,
        pluginManager: PluginManager = .shared,
        isMarketplaceVerified: Bool = false,
        linkDevelopmentFolder: Bool = false,
        onInstalled: ((PluginRecord) -> ())? = nil
    ) {
        self.sourceURL = sourceURL
        self.pluginManager = pluginManager
        self.isMarketplaceVerified = isMarketplaceVerified
        self.linkDevelopmentFolder = linkDevelopmentFolder
        self.onInstalled = onInstalled
    }

    // MARK: Internal

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            if let loadError {
                errorContent(loadError)
            } else if let manifest = activeManifest {
                inspectionContent(manifest: manifest)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            footerBar
        }
        .settingsSheetFrame(width: .standard, height: 580)
        .onExitCommand {
            dismiss()
        }
        .onAppear {
            inspectSource()
        }
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss

    @State private var inspection: PluginPackageInspection?
    @State private var existingRecord: PluginRecord?
    @State private var loadError: String?
    @State private var installError: String?
    @State private var approveLoopback = false
    @State private var approveIntranet = false
    @State private var approveDirectSecretRead = false
    @State private var approveBuiltInServices = false
    @State private var isInstalling = false

    private let sourceURL: URL
    private let pluginManager: PluginManager
    private let isMarketplaceVerified: Bool
    private let linkDevelopmentFolder: Bool
    private let onInstalled: ((PluginRecord) -> ())?

    private var activeManifest: PluginManifest? {
        inspection?.manifest
    }

    private var isLinkedDevelopmentFolder: Bool {
        linkDevelopmentFolder && !(inspection?.isArchive ?? true)
    }

    private var isUpdate: Bool {
        existingRecord != nil
    }

    private var canInstall: Bool {
        guard let manifest = activeManifest, loadError == nil, !isInstalling else { return false }
        guard PluginCompatibility.isCompatible(manifest) else { return false }
        if manifest.requestedNetworkScopes.contains(.loopback), !approveLoopback {
            return false
        }
        if manifest.requestedNetworkScopes.contains(.intranet), !approveIntranet {
            return false
        }
        if manifest.requiresDirectSecretRead, !approveDirectSecretRead {
            return false
        }
        if manifest.requiresBuiltInServicesPermission, !approveBuiltInServices {
            return false
        }
        return true
    }

    private var headerBar: some View {
        Text(isUpdate ? "plugin.install.title.update" : "plugin.install.title.install")
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
    }

    private var footerBar: some View {
        HStack {
            if let installError, !installError.isEmpty {
                Text(verbatim: installError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            Spacer()

            Button("common.cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .frame(minWidth: 76)

            if activeManifest != nil, loadError == nil {
                Button(isUpdate ? "plugin.install.button.update" : "plugin.install.button.install") {
                    performInstall()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canInstall)
                .frame(minWidth: 84)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var marketplaceVerifiedBanner: some View {
        statusBanner(
            symbol: .checkmarkSealFill,
            tint: .green,
            titleKey: "plugin.install.verified.title",
            messageKey: "plugin.install.verified.message"
        )
    }

    private var unverifiedDeveloperBanner: some View {
        statusBanner(
            symbol: .exclamationmarkShieldFill,
            tint: .orange,
            titleKey: "plugin.install.unverified.title",
            messageKey: "plugin.install.unverified.message"
        )
    }

    @ViewBuilder
    private var iconPreview: some View {
        if let data = inspection?.iconData, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Image(systemSymbol: .puzzlepieceExtension)
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
        }
    }

    private func statusBanner(
        symbol: SFSymbol,
        tint: Color,
        titleKey: LocalizedStringKey,
        messageKey: LocalizedStringKey
    )
        -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemSymbol: symbol)
                .font(.title3)
                .foregroundStyle(tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(titleKey).font(.subheadline.weight(.semibold))
                Text(messageKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
    }

    @ViewBuilder
    private func errorContent(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemSymbol: .exclamationmarkTriangleFill)
                .font(.system(size: 32))
                .foregroundStyle(.orange)

            Text("plugin.install.invalid_package.title")
                .font(.headline)

            Text(verbatim: message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 460)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func inspectionContent(manifest: PluginManifest) -> some View {
        let isCompatible = PluginCompatibility.isCompatible(manifest)

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                pluginIdentityHeader(manifest: manifest)

                if isMarketplaceVerified {
                    marketplaceVerifiedBanner
                } else {
                    unverifiedDeveloperBanner
                }

                if !isCompatible {
                    incompatibilityBanner(manifest)
                }

                permissionsCard(manifest: manifest)

                if isUpdate {
                    Text("plugin.install.update.preserves_state")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("plugin.install.default_disabled_notice")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder
    private func pluginIdentityHeader(manifest: PluginManifest) -> some View {
        HStack(alignment: .top, spacing: 14) {
            iconPreview
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: manifest.name)
                        .font(.title3.weight(.semibold))

                    if let existing = existingRecord {
                        Text(verbatim: "v\(existing.manifest.version) → v\(manifest.version)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: "v\(manifest.version)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if isLinkedDevelopmentFolder {
                        PluginBadge(titleKey: "plugin.status.dev_folder", tint: .purple)
                    }

                    PluginCapabilityBadges(manifest: manifest)
                }

                HStack(spacing: 8) {
                    if let author = manifest.author {
                        Text("plugin.install.author \(author.name)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Text(verbatim: manifest.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }

                if let description = manifest.description, !description.isEmpty {
                    Text(verbatim: description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
        }
    }

    @ViewBuilder
    private func incompatibilityBanner(_ manifest: PluginManifest) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemSymbol: .xmarkOctagonFill)
                .font(.title3)
                .foregroundStyle(.red)
                .padding(.top, 1)

            Text(
                "plugin.install.incompatible.message \(manifest.minAppVersion ?? "") \(PluginCompatibility.currentAppVersion)"
            )
            .font(.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.red.opacity(0.10))
        )
    }

    @ViewBuilder
    private func permissionsCard(manifest: PluginManifest) -> some View {
        let networkRules = manifest.permissions?.network ?? []
        let secretPermissions = manifest.permissions?.secrets
        let signing = secretPermissions?.signing ?? []
        let hasDirectSecretRead = manifest.requiresDirectSecretRead
        let actions = manifest.actions ?? []
        let hasAnyPermission = !networkRules.isEmpty
            || !signing.isEmpty
            || hasDirectSecretRead
            || manifest.hasExtendedPermissions
            || !actions.isEmpty

        VStack(alignment: .leading, spacing: 12) {
            Text("plugin.install.permissions.title")
                .font(.headline)

            if !hasAnyPermission {
                Text("plugin.install.permissions.none")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                if !networkRules.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(networkRules.enumerated()), id: \.offset) { index, rule in
                            if index > 0 {
                                Divider()
                            }
                            PluginNetworkRuleRow(rule: rule)
                        }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                }

                if manifest.hasExtendedPermissions {
                    VStack(alignment: .leading, spacing: 8) {
                        PluginExtendedPermissionsRows(manifest: manifest)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
                }

                if !actions.isEmpty {
                    PluginActionsListView(actions: actions)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                        )
                }

                if !signing.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        PluginBadge(titleKey: "plugin.permissions.signing.badge", tint: .green)
                        Text("plugin.install.permissions.signing \(signing.map(\.displayName).joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                approvalCheckboxes(for: manifest)
            }
        }
    }
}

// MARK: - Approvals & Installation Actions

extension PluginInstallView {
    @ViewBuilder
    private func approvalCheckboxes(for manifest: PluginManifest) -> some View {
        if manifest.requestedNetworkScopes.contains(.loopback) {
            approvalCheckbox(
                isOn: $approveLoopback,
                titleKey: "plugin.install.approve.loopback.title",
                descriptionKey: "plugin.install.approve.loopback.description"
            )
        }
        if manifest.requestedNetworkScopes.contains(.intranet) {
            approvalCheckbox(
                isOn: $approveIntranet,
                titleKey: "plugin.install.approve.intranet.title",
                descriptionKey: "plugin.install.approve.intranet.description"
            )
        }
        if manifest.requiresDirectSecretRead {
            VStack(alignment: .leading, spacing: 6) {
                approvalCheckbox(
                    isOn: $approveDirectSecretRead,
                    titleKey: "plugin.install.approve.direct_secret_read.title",
                    descriptionKey: "plugin.install.approve.direct_secret_read.description",
                    titleColor: .orange
                )
                if let reason = manifest.permissions?.secrets?.directReadReason, !reason.isEmpty {
                    Text("plugin.install.approve.direct_secret_read.reason \(reason)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 22)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if manifest.requiresBuiltInServicesPermission {
            approvalCheckbox(
                isOn: $approveBuiltInServices,
                titleKey: "plugin.install.approve.services.title",
                descriptionKey: "plugin.install.approve.services.description",
                titleColor: .orange
            )
        }
    }

    private func approvalCheckbox(
        isOn: Binding<Bool>,
        titleKey: LocalizedStringKey,
        descriptionKey: LocalizedStringKey,
        titleColor: Color = .primary
    )
        -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(titleKey).font(.subheadline.weight(.medium)).foregroundStyle(titleColor)
                Text(descriptionKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func inspectSource() {
        do {
            let result = try pluginManager.inspectPackage(at: sourceURL)
            inspection = result
            existingRecord = pluginManager.plugin(id: result.manifest.id)
            if let existing = existingRecord {
                approveLoopback = existing.approvedNetworkScopeSet.contains(.loopback)
                approveIntranet = existing.approvedNetworkScopeSet.contains(.intranet)
                approveDirectSecretRead = existing.approvedDirectSecretRead
                approveBuiltInServices = existing.approvedBuiltInServices
            }
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func performInstall() {
        guard let inspection, !isInstalling else { return }
        isInstalling = true
        installError = nil

        var scopes: Set<PluginNetworkScope> = [.publicHTTPS]
        if approveLoopback { scopes.insert(.loopback) }
        if approveIntranet { scopes.insert(.intranet) }

        do {
            let record: PluginRecord
            if inspection.isArchive {
                record = try pluginManager.installArchive(
                    at: inspection.sourceURL,
                    approvedNetworkScopes: scopes,
                    approvedDirectSecretRead: approveDirectSecretRead,
                    approvedBuiltInServices: approveBuiltInServices
                )
            } else if linkDevelopmentFolder {
                record = try pluginManager.loadDevelopmentFolder(
                    at: inspection.sourceURL,
                    approvedNetworkScopes: scopes,
                    approvedDirectSecretRead: approveDirectSecretRead,
                    approvedBuiltInServices: approveBuiltInServices
                )
            } else {
                record = try pluginManager.installFolder(
                    from: inspection.sourceURL,
                    approvedNetworkScopes: scopes,
                    approvedDirectSecretRead: approveDirectSecretRead,
                    approvedBuiltInServices: approveBuiltInServices
                )
            }
            if !record.enabled, record.manifest.primaryService != nil, pluginManager === PluginManager.shared {
                ServiceStore.shared.setServiceEnabledAcrossWindows(false, serviceType: record.serviceType)
            }
            onInstalled?(record)
            dismiss()
        } catch {
            installError = error.localizedDescription
            isInstalling = false
        }
    }
}
