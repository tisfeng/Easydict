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
        let move = drag.flatMap { proposedMove(from: $0.source, at: $0.value.location) }
        Section {
            ForEach(manager.records) { record in
                let row = DictionaryRow(record: record, reorder: reorderGesture(for: record))
                let rowDrag = drag?.source == record.id ? drag : nil
                row
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        rowFrames[record.id] = $0
                    }
                    .onDisappear { rowFrames[record.id] = nil }
                    .opacity(rowDrag == nil ? 1 : 0.4)
                    .overlay(alignment: move?.isDown == true ? .bottom : .top) {
                        if move?.target == record.id {
                            Rectangle().fill(Color.accentColor).frame(height: 2)
                        }
                    }
                    .preference(key: ServiceRowDragPreview.self, value: rowDrag.map {
                        ServiceRowDragPreview(
                            startFrame: $0.startFrame,
                            translation: $0.value.translation,
                            row: AnyView(row)
                        )
                    })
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
            .onGeometryChange(for: CGRect.self) { proxy in
                guard let bounds = proxy.bounds(of: .scrollView) else { return .zero }
                let origin = proxy.frame(in: .global).origin
                return bounds.offsetBy(dx: origin.x, dy: origin.y)
            } action: {
                viewport = $0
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

    private struct Move {
        let source: String
        let target: String
        let isDown: Bool
    }

    private static let importableContentTypes = [
        UTType(filenameExtension: "mdx") ?? .data,
        UTType(filenameExtension: "mdd") ?? .data,
    ]

    @ObservedObject private var manager = MDictManager.shared
    @State private var viewport: CGRect = .zero
    @State private var rowFrames: [String: CGRect] = [:]
    @GestureState private var drag: (source: String, startFrame: CGRect, value: DragGesture.Value)?
    @State private var isImporting = false
    @State private var showError = false
    @State private var importError: String?
    @State private var pendingGrant: (record: MDictDictionaryRecord, access: MDictResourceAccess)?

    // The grouped settings Form doesn't provide List's native onMove interaction.
    private func reorderGesture(for record: MDictDictionaryRecord) -> some Gesture {
        DragGesture(coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                // Scrolling changes the live drop targets, but not the origin of the drag.
                guard let startFrame = state?.startFrame ?? rowFrames[record.id] else { return }
                state = (record.id, startFrame, value)
            }
            .onEnded { value in
                guard let move = proposedMove(from: record.id, at: value.location),
                      let source = manager.records.firstIndex(where: { $0.id == move.source }),
                      let target = manager.records.firstIndex(where: { $0.id == move.target }) else { return }
                manager.moveDictionary(from: IndexSet(integer: source), to: move.isDown ? target + 1 : target)
            }
    }

    private func proposedMove(from id: String, at point: CGPoint) -> Move? {
        guard viewport.contains(point),
              let source = rowFrames[id],
              let target = rowFrames.min(by: { abs($0.value.midY - point.y) < abs($1.value.midY - point.y) }),
              target.key != id,
              target.value.insetBy(dx: 0, dy: -target.value.height / 2).contains(point) else { return nil }
        return Move(source: id, target: target.key, isDown: target.value.midY > source.midY)
    }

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
private struct DictionaryRow<Reorder: Gesture>: View {
    // MARK: Internal

    let record: MDictDictionaryRecord
    let reorder: Reorder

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
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(reorder)
            resourceMenu
            Toggle(isOn: Binding(
                get: { record.enabled },
                set: { manager.setEnabled($0, for: record) }
            )) {
                Text(verbatim: record.title)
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
