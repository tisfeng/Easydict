//
//  AnkiSettings.swift
//  Easydict
//
//  Created by leexiaobu on 2026/7/9.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - AnkiSettings

/// Edits Anki connection, card templates, and previews in a settings sheet.
struct AnkiSettings: View {
    // MARK: Internal

    var body: some View {
        let sheetSize = ModalSheetContainer<EmptyView>.clampedSize(width: 860, height: 620)
        return contentBody
            .frame(width: sheetSize.width, height: sheetSize.height)
            .onAppear {
                ensureMappings()
            }
            .onExitCommand {
                dismiss()
            }
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss

    @State private var isFetchingFields = false
    @State private var isLoadingPreview = false
    @State private var previewTextInput = ""
    @State private var previewServiceID = ServiceType.youdao.rawValue
    @State private var previewError: String?
    @State private var preview: AnkiPreview?
    @State private var previewRequestID = UUID()

    @Default(.enableAnkiConnect) private var enableAnkiConnect
    @Default(.ankiConnectEndpoint) private var ankiConnectEndpoint
    @Default(.ankiConnectDeck) private var ankiConnectDeck
    @Default(.ankiConnectModel) private var ankiConnectModel
    @Default(.ankiConnectFrontField) private var frontField
    @Default(.ankiConnectBackField) private var backField
    @Default(.ankiConnectModelFields) private var modelFields
    @Default(.ankiConnectFieldMappings) private var mappings

    private var contentBody: some View {
        VStack(spacing: 0) {
            Text("setting.advance.header.anki_connect")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

            Divider()

            Form {
                Section {
                    Toggle(isOn: $enableAnkiConnect) {
                        SettingRowLabel(titleKey: "setting.advance.enable_anki_connect")
                    }
                    endpointRow
                } header: {
                    Text("setting.advance.anki_connection_settings")
                }

                Section {
                    deckRow
                    modelRow
                    mappingRow
                } header: {
                    Text("setting.advance.anki_card_settings")
                }

                Section {
                    previewRow
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("setting.sheet.done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }
}

extension AnkiSettings {
    private var previewServiceTypes: [ServiceType] {
        if Defaults[.mdictDictionaries].contains(where: \.enabled) {
            return [.youdao, .appleDictionary, .mDict, .google]
        }

        return [.youdao, .appleDictionary, .google]
    }

    private var endpointRow: some View {
        LabeledContent {
            TextField(text: $ankiConnectEndpoint, prompt: Text(verbatim: "http://127.0.0.1:8765")) {
                EmptyView()
            }
            .frame(width: 260)
            .fixedSize(horizontal: true, vertical: false)
        } label: {
            SettingRowLabel(
                titleKey: "setting.advance.anki_endpoint",
                subtitleKey: "setting.advance.anki_endpoint.description"
            )
        }
    }

    private var deckRow: some View {
        LabeledContent {
            TextField(text: $ankiConnectDeck, prompt: Text(verbatim: "Default")) {
                EmptyView()
            }
            .frame(width: 180)
            .fixedSize(horizontal: true, vertical: false)
        } label: {
            SettingRowLabel(titleKey: "setting.advance.anki_deck")
        }
    }

    private var modelRow: some View {
        LabeledContent {
            TextField(text: $ankiConnectModel, prompt: Text(verbatim: "Basic")) {
                EmptyView()
            }
            .frame(width: 180)
            .fixedSize(horizontal: true, vertical: false)
        } label: {
            SettingRowLabel(titleKey: "setting.advance.anki_model")
        }
    }

    private var mappingRow: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 8) {
                AnkiFieldMappingView(mappings: $mappings, mappingConfig: mappingConfig)

                HStack(spacing: 8) {
                    Button {
                        addMapping()
                    } label: {
                        Label("setting.advance.anki_add_mapping", systemSymbol: .plus)
                    }
                    .buttonStyle(.borderless)

                    Button {
                        fetchFields()
                    } label: {
                        if isFetchingFields {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemSymbol: .arrowClockwise)
                        }
                    }
                    .disabled(isFetchingFields)
                    .help(Text("setting.advance.anki_fetch_fields"))
                }
            }
        } label: {
            SettingRowLabel(
                titleKey: "setting.advance.anki_field_mapping",
                subtitleKey: "setting.advance.anki_field_mapping.description"
            )
        }
    }

    private var previewRow: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 8) {
                    Picker(selection: $previewServiceID) {
                        ForEach(previewServiceTypes, id: \.rawValue) { serviceType in
                            Text(verbatim: previewServiceName(serviceType))
                                .tag(serviceType.rawValue)
                        }
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .frame(width: 200)

                    TextField(
                        text: $previewTextInput,
                        prompt: Text("setting.advance.anki_preview_word_prompt")
                    ) {
                        EmptyView()
                    }
                    .frame(width: 180)

                    Button {
                        Task {
                            await loadPreview()
                        }
                    } label: {
                        if isLoadingPreview {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("setting.advance.anki_preview_query", systemSymbol: .magnifyingglass)
                        }
                    }
                    .disabled(isLoadingPreview)
                }

                if let previewError {
                    Text(verbatim: previewError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(width: 430, alignment: .leading)
                }

                if let preview { AnkiPreviewView(preview: preview) }
            }
        } label: {
            SettingRowLabel(
                titleKey: "setting.advance.anki_preview",
                subtitleKey: "setting.advance.anki_preview.description"
            )
        }
        .onChange(of: previewTextInput) { _ in
            clearPreview()
        }
        .onChange(of: previewServiceID) { _ in
            clearPreview()
        }
    }

    private func fetchFields() {
        let requestedModel = ankiConnectModel.trim()
        let targetScreen = NSApp.keyWindow?.screen
        isFetchingFields = true
        AnkiConnectClient.shared.fetchModelFieldNames { success, fields, message in
            isFetchingFields = false
            guard requestedModel == ankiConnectModel.trim() else { return }

            guard success else {
                AppToast.banner(message, kind: .error, on: targetScreen)
                return
            }

            guard !fields.isEmpty else {
                AppToast.banner(
                    NSLocalizedString("anki.connect.insufficient_fields", comment: ""),
                    kind: .warning,
                    on: targetScreen
                )
                return
            }

            let shouldReplaceMappings = mappingConfig.shouldReplace(mappings)
            modelFields = fields
            if shouldReplaceMappings {
                mappings = AnkiMappingConfig(fields: fields, front: frontField, back: backField).defaults
            }
            AppToast.banner(message, kind: .success, on: targetScreen)
        }
    }

    private var mappingConfig: AnkiMappingConfig {
        AnkiMappingConfig(fields: modelFields, front: frontField, back: backField)
    }

    private func ensureMappings() {
        if mappings.isEmpty {
            mappings = mappingConfig.defaults
        }
    }

    private func addMapping() {
        ensureMappings()
        let next = mappingConfig.nextMapping(after: mappings)
        mappings.append(next)
    }

    private func loadPreview() async {
        let text = previewTextInput.trim()
        guard !text.isEmpty else {
            previewError = NSLocalizedString("anki.connect.preview_empty_word", comment: "")
            preview = nil
            return
        }

        let requestID = UUID()
        previewRequestID = requestID
        isLoadingPreview = true
        clearPreview()
        let serviceID = resolvedServiceID()
        previewServiceID = serviceID

        let response: Result<QueryResult, Error>
        do {
            response = .success(try await AnkiPreviewQuery.query(text: text, serviceID: serviceID))
        } catch {
            response = .failure(error)
        }

        guard previewRequestID == requestID else { return }
        isLoadingPreview = false
        guard text == previewTextInput.trim(), serviceID == resolvedServiceID() else { return }

        switch response {
        case let .success(result):
            preview = AnkiTemplateRenderer.preview(from: result, mappings: mappingConfig.resolved(mappings))
        case let .failure(error):
            previewError = error.localizedDescription
        }
    }

    private func resolvedServiceID() -> String {
        let serviceIDs = previewServiceTypes.map(\.rawValue)
        if serviceIDs.contains(previewServiceID) {
            return previewServiceID
        }

        return serviceIDs.first ?? ServiceType.youdao.rawValue
    }

    private func previewServiceName(_ serviceType: ServiceType) -> String {
        QueryServiceFactory.shared.service(withTypeId: serviceType.rawValue)?.name() ?? serviceType.rawValue
    }

    private func clearPreview() {
        previewError = nil
        preview = nil
    }
}
