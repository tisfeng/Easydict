//
//  PluginFilePicker.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Foundation
import SFSafeSymbols
import SwiftUI
import UniformTypeIdentifiers

// MARK: - PluginFilePicker

@MainActor
enum PluginFilePicker {
    static let pluginArchiveUTType = UTType(filenameExtension: "edictplugin") ?? .zip

    /// Picks a `.edictplugin` archive file or an unpacked plugin folder.
    static func pickPackageOrFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [pluginArchiveUTType, .folder]
        panel.message = I18nHelper.localizedString("plugin.picker.package_or_folder.message")
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Picks an unpacked local plugin development folder.
    static func pickDevelopmentFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = I18nHelper.localizedString("plugin.picker.dev_folder.message")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - PluginCompatibility

enum PluginCompatibility {
    // MARK: Internal

    static var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    static func isCompatible(_ manifest: PluginManifest, appVersion: String = currentAppVersion) -> Bool {
        guard manifest.manifestVersion == 1, manifest.apiVersion == 1 else {
            return false
        }
        guard let minAppVersion = manifest.minAppVersion, !minAppVersion.isEmpty else {
            return true
        }
        return compareVersions(appVersion, minAppVersion) != .orderedAscending
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsParts = numericVersionParts(lhs)
        let rhsParts = numericVersionParts(rhs)
        let count = max(lhsParts.count, rhsParts.count)
        for index in 0 ..< count {
            let left = index < lhsParts.count ? lhsParts[index] : 0
            let right = index < rhsParts.count ? rhsParts[index] : 0
            if left < right { return .orderedAscending }
            if left > right { return .orderedDescending }
        }
        return .orderedSame
    }

    // MARK: Private

    private static func numericVersionParts(_ version: String) -> [Int] {
        let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        return core.split(separator: ".").map { Int($0) ?? 0 }
    }
}

// MARK: - PluginBadge

struct PluginBadge: View {
    // MARK: Internal

    let titleKey: LocalizedStringKey
    let tint: Color
    var isSelected: Bool = false

    var body: some View {
        Text(titleKey)
            .font(.caption2.weight(.medium))
            .foregroundStyle(effectiveColor)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(effectiveColor.opacity(0.12))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(effectiveColor.opacity(0.28), lineWidth: 0.5)
            }
    }

    // MARK: Private

    private var effectiveColor: Color {
        isSelected ? .white : tint
    }
}

// MARK: - PluginNetworkRuleRow

struct PluginNetworkRuleRow: View {
    // MARK: Internal

    let rule: PluginManifestNetworkRule

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                PluginBadge(titleKey: scopeTitleKey, tint: scopeTint)

                Text(verbatim: rule.origin)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text(verbatim: rule.methods.map { $0.uppercased() }.joined(separator: ", "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            if let paths = rule.paths, !paths.isEmpty {
                Text("plugin.permissions.paths \(paths.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let reason = rule.reason, !reason.isEmpty {
                Text(verbatim: reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Private

    private var scopeTitleKey: LocalizedStringKey {
        switch rule.scope {
        case .publicHTTPS:
            "plugin.permissions.scope.public_https"
        case .loopback:
            "plugin.permissions.scope.loopback"
        case .intranet:
            "plugin.permissions.scope.intranet"
        }
    }

    private var scopeTint: Color {
        switch rule.scope {
        case .publicHTTPS:
            .blue
        case .intranet, .loopback:
            .orange
        }
    }
}

// MARK: - PluginSigningAlgorithm Display

extension PluginSigningAlgorithm {
    var displayName: String {
        switch self {
        case .hmacSHA256:
            "HMAC-SHA256"
        case .sha256:
            "SHA-256"
        case .md5:
            "MD5"
        }
    }
}

// MARK: - PluginCapabilityBadges

struct PluginCapabilityBadges: View {
    let manifest: PluginManifest

    var body: some View {
        if manifest.hasStreamingService {
            PluginBadge(titleKey: "plugin.badge.streaming", tint: .teal)
        }
    }
}

// MARK: - PluginExtendedPermissionsRows

/// Renders Phase 2 & Phase 3 host permissions (`storage`, `clipboard`, `context`, `ui`, `services`, `vocabulary`)
/// in a consistent compact layout shared by `PluginInstallView` and `PluginOptionsView`.
struct PluginExtendedPermissionsRows: View {
    // MARK: Internal

    let manifest: PluginManifest

    var body: some View {
        if let permissions = manifest.permissions {
            if permissions.allowsStorage {
                permissionRow(
                    badgeKey: "plugin.permissions.badge.storage",
                    tint: .blue,
                    detail: Text("plugin.permissions.storage.description")
                )
            }

            if let clipboard = permissions.clipboard, !clipboard.isEmpty {
                permissionRow(
                    badgeKey: "plugin.permissions.badge.clipboard",
                    tint: .blue,
                    detail: Text("plugin.permissions.clipboard.description")
                )
            }

            if let context = permissions.context, !context.isEmpty {
                permissionRow(
                    badgeKey: "plugin.permissions.badge.context",
                    tint: .blue,
                    detail: Text("plugin.permissions.context.description")
                )
            }

            if let uiScopes = permissions.ui, !uiScopes.isEmpty {
                permissionRow(
                    badgeKey: "plugin.permissions.badge.ui",
                    tint: .blue,
                    detail: Text("plugin.permissions.ui.description \(formattedUIScopes(uiScopes))")
                )
            }

            if permissions.allowAllBuiltInServices {
                permissionRow(
                    badgeKey: "setting.service.group.built_in",
                    tint: .orange,
                    detail: Text("plugin.permissions.services.all_builtin")
                )
            } else if let services = permissions.services, !services.isEmpty {
                permissionRow(
                    badgeKey: "setting.service.group.built_in",
                    tint: .orange,
                    detail: Text("plugin.permissions.services.specific \(services.joined(separator: ", "))")
                )
            }

            if let vocabulary = permissions.vocabulary, !vocabulary.isEmpty {
                permissionRow(
                    badgeKey: "plugin.permissions.badge.vocabulary",
                    tint: .blue,
                    detail: Text("plugin.permissions.vocabulary.description")
                )
            }
        }
    }

    // MARK: Private

    @ViewBuilder
    private func permissionRow(
        badgeKey: LocalizedStringKey,
        tint: Color,
        detail: Text
    )
        -> some View {
        HStack(alignment: .top, spacing: 8) {
            PluginBadge(titleKey: badgeKey, tint: tint)
            detail
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func formattedUIScopes(_ scopes: [String]) -> String {
        scopes.map { scope in
            switch scope {
            case "toast":
                I18nHelper.localizedString("plugin.permissions.ui.scope.toast")
            case "text":
                I18nHelper.localizedString("plugin.permissions.ui.scope.text")
            case "query":
                I18nHelper.localizedString("plugin.permissions.ui.scope.query")
            default:
                scope
            }
        }
        .joined(separator: ", ")
    }
}

// MARK: - PluginActionsListView

/// Displays the list of query-result actions declared by a plugin.
struct PluginActionsListView: View {
    let actions: [PluginActionDefinition]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("plugin.permissions.actions.title")
                .font(.subheadline.weight(.medium))

            ForEach(actions) { action in
                HStack(alignment: .top, spacing: 8) {
                    if let iconName = action.icon, !iconName.isEmpty,
                       SFSymbol.allSymbols.contains(SFSymbol(rawValue: iconName)) {
                        Image(systemSymbol: SFSymbol(rawValue: iconName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 14, alignment: .center)
                            .padding(.top, 2)
                    } else {
                        Image(systemSymbol: .boltFill)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 14, alignment: .center)
                            .padding(.top, 2)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: action.title)
                            .font(.caption.weight(.medium))

                        if let description = action.description, !description.isEmpty {
                            Text(verbatim: description)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}
