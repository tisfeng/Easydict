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
                ForEach($mappings) { mapping in
                    mappingControl(mapping)
                }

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

                previewContent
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

    @ViewBuilder
    private var previewContent: some View {
        if let preview {
            VStack(alignment: .leading, spacing: 12) {
                previewVariablesSection(preview.values)

                if !preview.fields.isEmpty {
                    Divider()
                    previewRenderedFieldsSection(preview.fields)
                }
            }
            .frame(width: 430, alignment: .leading)
            .padding(10)
            .background(Color(NSColor.controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )
        }
    }

    private func previewVariablesSection(_ values: [AnkiVariablePreview]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("setting.advance.anki_preview_variables")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(values) { value in
                previewVariableRow(value)
            }
        }
    }

    private func previewRenderedFieldsSection(_ fields: [AnkiFieldPreview]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("setting.advance.anki_preview_rendered_fields")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(fields) { field in
                previewRenderedFieldRow(field)
            }
        }
    }

    private func mappingControl(_ mapping: Binding<AnkiFieldMapping>) -> some View {
        let mappingID = mapping.wrappedValue.id
        return HStack(alignment: .top, spacing: 8) {
            Picker(selection: mapping.ankiField) {
                ForEach(mappingConfig.options(including: mapping.wrappedValue.ankiField), id: \.self) { field in
                    Text(verbatim: field)
                        .tag(field)
                }
            } label: {
                EmptyView()
            }
            .labelsHidden()
            .frame(width: 140)

            Image(systemSymbol: .arrowRight)
                .foregroundStyle(.secondary)
                .padding(.top, 8)

            TextEditorWithPlaceholder(
                text: mapping.template,
                placeholder: "setting.advance.anki_template_placeholder",
                font: .body,
                lineSpacing: 3
            )
            .frame(width: 260)
            .frame(minHeight: 48, maxHeight: 88)
            .padding(.horizontal, 3)
            .padding(.vertical, 4)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )

            Menu {
                ForEach(AnkiVariable.allCases) { field in
                    Button {
                        guard let index = mappings.firstIndex(where: { $0.id == mappingID }) else { return }
                        mappings[index].insertToken(field)
                    } label: {
                        HStack {
                            Text(verbatim: field.templateToken)
                            Text(field.localizedTitle)
                        }
                    }
                }
            } label: {
                Image(systemSymbol: .plus)
            }
            .buttonStyle(.borderless)
            .help(Text("setting.advance.anki_insert_variable"))
            .padding(.top, 6)

            Button {
                removeMapping(id: mappingID)
            } label: {
                Image(systemSymbol: .minusCircle)
            }
            .buttonStyle(.borderless)
            .disabled(mappings.count <= 1)
            .help(Text("setting.advance.anki_remove_mapping"))
            .padding(.top, 6)
        }
    }

    private func previewVariableRow(_ value: AnkiVariablePreview) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: value.field.templateToken)
                    .font(.caption)
                Text(value.field.localizedTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 106, alignment: .leading)

            Text(verbatim: displayPreviewText(value.value))
                .font(.caption)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func previewRenderedFieldRow(_ field: AnkiFieldPreview) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: field.ankiField)
                    .font(.caption)
                Text(verbatim: field.template)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(width: 106, alignment: .leading)

            Text(verbatim: displayPreviewText(field.value))
                .font(.caption)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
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

    private func removeMapping(id: UUID) {
        guard mappings.count > 1 else { return }
        mappings.removeAll { $0.id == id }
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

    private func displayPreviewText(_ text: String) -> String {
        let value = text.trim()
        return value.isEmpty ? I18nHelper.localizedString("setting.advance.anki_preview_empty") : value
    }

    private func clearPreview() {
        previewError = nil
        preview = nil
    }
}
