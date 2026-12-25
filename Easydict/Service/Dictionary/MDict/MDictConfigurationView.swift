//
//  MDictConfigurationView.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI
import UniformTypeIdentifiers

// MARK: - MDictConfigurationView

/// SwiftUI configuration panel for the MDict service.
///
/// Lists imported dictionaries, allows toggling, reordering, explicit removal,
/// and importing new MDX files via a file picker.
struct MDictConfigurationView: View {
    // MARK: Internal

    var body: some View {
        Section {
            ForEach(manager.records) { record in
                DictionaryRow(record: record)
            }
            .onMove { from, to in
                manager.moveDictionary(from: from, to: to)
            }
            .onDelete { offsets in
                manager.removeDictionary(at: offsets)
            }
        } header: {
            HStack {
                Text("service.mdict.section.dictionaries")
                Spacer()
                Button {
                    isImporting = true
                } label: {
                    Label("service.mdict.button.import", systemSymbol: .plus)
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        } footer: {
            if manager.records.isEmpty {
                Text("service.mdict.hint.no_dictionaries")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } else {
                Text("service.mdict.resources.hint")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: Self.importableContentTypes,
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .confirmationDialog(
            I18nHelper.localizedString("service.mdict.resources.reuse"),
            isPresented: Binding(get: { pendingGrant != nil }, set: { if !$0 { pendingGrant = nil } }),
            titleVisibility: .visible,
            presenting: pendingGrant
        ) { grant in
            Button(I18nHelper.localizedString("service.mdict.resources.allow")) {
                manager.setResourceAccess(grant.access, for: grant.record)
            }
            Button(I18nHelper.localizedString("common.cancel"), role: .cancel) {}
        } message: { grant in
            Text(verbatim: ([grant.record.mdxURL.lastPathComponent] + grant.access.paths).joined(separator: "\n"))
        }
        .alert(
            I18nHelper.localizedString("service.mdict.error.import_failed"),
            isPresented: $showError
        ) {
            Button(I18nHelper.localizedString("common.ok")) { showError = false }
        } message: {
            Text(importError ?? "")
        }
    }

    // MARK: Private

    private static let importableContentTypes = [
        UTType(filenameExtension: "mdx") ?? .data,
        UTType(filenameExtension: "mdd") ?? .data,
    ]

    @ObservedObject private var manager = MDictManager.shared
    @State private var isImporting = false
    @State private var showError = false
    @State private var importError: String?
    @State private var pendingGrant: (record: MDictDictionaryRecord, access: MDictResourceAccess)?

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let previous = manager.records.first { $0.mdxPath == url.path }
                try manager.importDictionary(mdxURL: url)
                if let previous, let access = previous.resourceAccess, !access.applies(to: url),
                   let renewed = access.renewed(for: url) {
                    pendingGrant = (previous, renewed)
                }
            } catch {
                importError = error.localizedDescription
                showError = true
            }
        case let .failure(error):
            importError = error.localizedDescription
            showError = true
        }
    }
}

// MARK: - DictionaryRow

/// A single row in the MDict dictionary list showing title and enable toggle.
private struct DictionaryRow: View {
    // MARK: Internal

    let record: MDictDictionaryRecord

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .lineLimit(1)
                Text(URL(fileURLWithPath: record.mdxPath).lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            resourceMenu
            Toggle(isOn: Binding(
                get: { record.enabled },
                set: { manager.setEnabled($0, for: record) }
            )) {
                EmptyView()
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()

            Button(role: .destructive) {
                manager.removeDictionary(record)
            } label: {
                Label("common.delete", systemSymbol: .trash)
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
        .alert("service.mdict.resources.invalid", isPresented: $showInvalidSelection) {
            Button("common.ok") {}
        }
    }

    // MARK: Private

    @ObservedObject private var manager = MDictManager.shared
    @State private var showInvalidSelection = false

    private var resourceMenu: some View {
        Menu {
            Button("service.mdict.resources.choose") { chooseResources() }
            if let access = record.resourceAccess {
                ForEach(access.paths, id: \.self) { path in
                    Text(verbatim: path)
                }
                Divider()
                Button("service.mdict.resources.revoke") {
                    manager.setResourceAccess(nil, for: record)
                }
            }
        } label: {
            Label("service.mdict.resources.title", systemSymbol: record.resourceAccess == nil ? .folder : .folderFill)
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("service.mdict.resources.title")
    }

    private func chooseResources() {
        let panel = NSOpenPanel()
        panel.directoryURL = record.mdxURL.deletingLastPathComponent()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.folder] + MDictResources.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = I18nHelper.localizedString("service.mdict.resources.message")
        guard panel.runModal() == .OK else { return }
        guard let access = MDictResourceAccess(mdxURL: record.mdxURL, selection: panel.urls) else {
            showInvalidSelection = true
            return
        }
        manager.setResourceAccess(access, for: record)
    }
}
