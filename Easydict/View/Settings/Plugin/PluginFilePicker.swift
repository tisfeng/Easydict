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

// MARK: - PluginNetworkAccessRow

struct PluginNetworkAccessRow: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            PluginBadge(titleKey: "plugin.permissions.badge.network", tint: .blue)
            Text("plugin.permissions.network.description")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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

// MARK: - PluginServicesSummary

struct PluginServicesSummary: View {
    let manifest: PluginManifest

    var body: some View {
        if let ids = manifest.permissions?.legacyServices, !ids.isEmpty {
            Text("plugin.permissions.services.specific \(ids.joined(separator: ", "))")
        } else if manifest.requiresBuiltInServicesPermission {
            Text("plugin.permissions.services.all_builtin")
        }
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
