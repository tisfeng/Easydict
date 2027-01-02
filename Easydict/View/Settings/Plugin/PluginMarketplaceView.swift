//
//  PluginMarketplaceView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/29.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - PluginMarketplaceView

/// In-app plugin marketplace tab displaying verified and community plugins from the remote registry,
/// with search, category filtering, offline cache fallback, and SHA-256 verified downloads.
struct PluginMarketplaceView: View {
    // MARK: Lifecycle

    init(
        installedPlugins: [PluginRecord],
        marketplaceService: PluginMarketplaceService = .shared,
        onReadyToInstall: @escaping (URL, Bool) -> (),
        onInstallLocalFile: @escaping () -> ()
    ) {
        self.installedPlugins = installedPlugins
        self.marketplaceService = marketplaceService
        self.onReadyToInstall = onReadyToInstall
        self.onInstallLocalFile = onInstallLocalFile
    }

    // MARK: Internal

    var body: some View {
        VStack(spacing: 0) {
            filterToolbar

            Divider()

            if isFromCache, !entries.isEmpty {
                offlineCacheBanner
                Divider()
            }

            contentView
        }
        .task {
            guard !hasLoadedOnce else { return }
            await loadRegistry()
        }
        .alert(
            "plugin.marketplace.download_error.title",
            isPresented: Binding(
                get: { downloadErrorMessage != nil },
                set: { if !$0 { downloadErrorMessage = nil } }
            )
        ) {
            Button("common.ok") {
                downloadErrorMessage = nil
            }
        } message: {
            Text(verbatim: downloadErrorMessage ?? "")
        }
    }

    // MARK: Private

    private enum FilterCategory: String, CaseIterable, Identifiable {
        case all
        case translation
        case dictionary
        case action

        // MARK: Internal

        var id: String { rawValue }

        var titleKey: LocalizedStringKey {
            switch self {
            case .all:
                "plugin.marketplace.category.all"
            case .translation:
                "anki.easydict_field.translation"
            case .dictionary:
                "service.configuration.openai.dictionary.title"
            case .action:
                "plugin.marketplace.category.action"
            }
        }

        func matches(_ category: PluginMarketplaceCategory) -> Bool {
            switch self {
            case .all:
                true
            case .translation:
                category == .translation
            case .dictionary:
                category == .dictionary
            case .action:
                category == .action
            }
        }
    }

    @State private var entries: [PluginMarketplaceEntry] = []
    @State private var isLoading = false
    @State private var isFromCache = false
    @State private var hasLoadedOnce = false
    @State private var loadFailed = false
    @State private var searchText = ""
    @State private var selectedCategory: FilterCategory = .all
    @State private var downloadingPluginID: String?
    @State private var downloadErrorMessage: String?

    private let installedPlugins: [PluginRecord]
    private let marketplaceService: PluginMarketplaceService
    private let onReadyToInstall: (URL, Bool) -> ()
    private let onInstallLocalFile: () -> ()

    private var installedPluginMap: [String: PluginRecord] {
        Dictionary(uniqueKeysWithValues: installedPlugins.map { ($0.id, $0) })
    }

    private var filteredEntries: [PluginMarketplaceEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            guard selectedCategory.matches(entry.category) else { return false }
            guard !query.isEmpty else { return true }
            return entry.name.lowercased().contains(query)
                || entry.description.lowercased().contains(query)
                || entry.author.lowercased().contains(query)
                || entry.id.lowercased().contains(query)
                || entry.tags.contains { $0.lowercased().contains(query) }
        }
    }

    private var filterToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemSymbol: .magnifyingglass)
                    .foregroundStyle(.secondary)
                    .font(.callout)

                TextField("plugin.marketplace.search.placeholder", text: $searchText)
                    .textFieldStyle(.plain)

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemSymbol: .xmarkCircleFill)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .frame(minWidth: 180, maxWidth: 240)

            HStack(spacing: 6) {
                ForEach(FilterCategory.allCases) { category in
                    categoryPill(for: category)
                }
            }

            Spacer(minLength: 8)

            Button {
                Task {
                    await loadRegistry()
                }
            } label: {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemSymbol: .arrowClockwise)
                }
            }
            .buttonStyle(.borderless)
            .disabled(isLoading)
            .help("plugin.marketplace.refresh")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var offlineCacheBanner: some View {
        HStack(spacing: 8) {
            Image(systemSymbol: .icloudSlash)
                .foregroundStyle(.secondary)
            Text("plugin.marketplace.offline_cache.banner")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.08))
    }

    @ViewBuilder
    private var contentView: some View {
        if isLoading, entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("plugin.marketplace.loading")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loadFailed, entries.isEmpty {
            unavailableStateView
        } else if entries.isEmpty {
            emptyRegistryView
        } else if filteredEntries.isEmpty {
            emptySearchView
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(filteredEntries) { entry in
                        PluginMarketplaceCard(
                            entry: entry,
                            installedRecord: installedPluginMap[entry.id],
                            hasUpdate: installedPluginMap[entry.id].map {
                                marketplaceService.hasUpdate(for: entry, installedVersion: $0.manifest.version)
                            } ?? false,
                            isDownloading: downloadingPluginID == entry.id,
                            isAnotherDownloadActive: downloadingPluginID != nil && downloadingPluginID != entry.id,
                            onInstallOrUpdate: {
                                Task {
                                    await downloadAndInstall(entry)
                                }
                            }
                        )
                    }
                }
                .padding(16)
            }
        }
    }

    private var unavailableStateView: some View {
        VStack(spacing: 12) {
            Image(systemSymbol: .icloudSlash)
                .font(.system(size: 34))
                .foregroundStyle(.secondary)

            Text("plugin.marketplace.unavailable.title")
                .font(.headline)

            Text("plugin.marketplace.unavailable.description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            HStack(spacing: 10) {
                Button("common.retry") {
                    Task {
                        await loadRegistry()
                    }
                }
                .buttonStyle(.borderedProminent)

                Button("plugin.manager.action.install") {
                    onInstallLocalFile()
                }
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyRegistryView: some View {
        VStack(spacing: 12) {
            Image(systemSymbol: .puzzlepieceExtension)
                .font(.system(size: 34))
                .foregroundStyle(.secondary)

            Text("plugin.marketplace.empty.title")
                .font(.headline)

            Text("plugin.marketplace.empty.description")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptySearchView: some View {
        VStack(spacing: 10) {
            Image(systemSymbol: .magnifyingglass)
                .font(.system(size: 28))
                .foregroundStyle(.secondary)

            Text("plugin.marketplace.no_results.title")
                .font(.headline)

            Button("plugin.marketplace.action.clear_filters") {
                searchText = ""
                selectedCategory = .all
            }
            .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func categoryPill(for category: FilterCategory) -> some View {
        let isSelected = selectedCategory == category
        Button {
            selectedCategory = category
        } label: {
            Text(category.titleKey)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.07))
                )
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func loadRegistry() async {
        guard !isLoading else { return }
        isLoading = true
        loadFailed = false

        do {
            let result = try await marketplaceService.fetchRegistry()
            entries = result.registry.plugins
            isFromCache = result.isFromCache
            loadFailed = false
        } catch {
            if entries.isEmpty {
                loadFailed = true
            }
        }

        hasLoadedOnce = true
        isLoading = false
    }

    @MainActor
    private func downloadAndInstall(_ entry: PluginMarketplaceEntry) async {
        guard downloadingPluginID == nil else { return }
        downloadingPluginID = entry.id
        defer { downloadingPluginID = nil }

        do {
            let packageURL = try await marketplaceService.downloadVerifiedPackage(for: entry)
            onReadyToInstall(packageURL, entry.verified)
        } catch {
            downloadErrorMessage = error.localizedDescription
        }
    }
}

// MARK: - PluginMarketplaceCard

private struct PluginMarketplaceCard: View {
    // MARK: Internal

    let entry: PluginMarketplaceEntry
    let installedRecord: PluginRecord?
    let hasUpdate: Bool
    let isDownloading: Bool
    let isAnotherDownloadActive: Bool
    let onInstallOrUpdate: () -> ()

    var body: some View {
        HStack(spacing: 14) {
            iconView
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    Text(verbatim: "v\(entry.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if entry.verified {
                        HStack(spacing: 3) {
                            Image(systemSymbol: .checkmarkSealFill)
                                .font(.caption2)
                            Text("plugin.marketplace.badge.verified")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.green.opacity(0.12))
                        )
                    }
                }

                Text(verbatim: entry.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Text(verbatim: entry.author)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    PluginBadge(titleKey: categoryBadgeKey, tint: .secondary)

                    if entry.permissionsSummary.requiresApiKey {
                        PluginBadge(titleKey: "plugin.marketplace.badge.api_key", tint: .orange)
                    }
                }
            }

            Spacer(minLength: 12)

            actionControl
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

    private var categoryBadgeKey: LocalizedStringKey {
        switch entry.category {
        case .translation:
            "anki.easydict_field.translation"
        case .dictionary:
            "service.configuration.openai.dictionary.title"
        case .action:
            "plugin.marketplace.category.action"
        case .other:
            "setting.general.other.header"
        }
    }

    @ViewBuilder
    private var iconView: some View {
        if let iconURLString = entry.iconURL, let url = URL(string: iconURLString) {
            AsyncImage(url: url) { phase in
                switch phase {
                case let .success(image):
                    image
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                default:
                    fallbackIcon
                }
            }
        } else {
            fallbackIcon
        }
    }

    private var fallbackIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            Image(systemSymbol: .puzzlepieceExtension)
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionControl: some View {
        if isDownloading {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 68)
        } else if installedRecord != nil, hasUpdate {
            Button("plugin.install.button.update") {
                onInstallOrUpdate()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isAnotherDownloadActive)
            .frame(minWidth: 68)
        } else if installedRecord != nil {
            Button("service.cli.installed") {}
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
                .frame(minWidth: 68)
        } else {
            Button("plugin.install.button.install") {
                onInstallOrUpdate()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isAnotherDownloadActive)
            .frame(minWidth: 68)
        }
    }
}
