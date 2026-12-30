//
//  PluginOptionsView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Foundation
import SFSafeSymbols
import SwiftUI

// MARK: - PluginOptionsView

/// Declarative SwiftUI configuration sections generated from `PluginManifest.options`.
/// Hosted directly inside `ServiceDetailView`'s outer grouped `Form` (no nested `Form` or `Section`).
struct PluginOptionsView: View {
    // MARK: Lifecycle

    init(service: PluginQueryService, pluginManager: PluginManager = .shared) {
        self.pluginID = service.pluginID
        self.service = service
        self.pluginManager = pluginManager
        _record = State(initialValue: pluginManager.plugin(id: service.pluginID))
        _disableAllPlugins = State(initialValue: pluginManager.disableAllPlugins)
    }

    init(pluginID: String, pluginManager: PluginManager = .shared) {
        self.pluginID = pluginID
        self.service = nil
        self.pluginManager = pluginManager
        _record = State(initialValue: pluginManager.plugin(id: pluginID))
        _disableAllPlugins = State(initialValue: pluginManager.disableAllPlugins)
    }

    // MARK: Internal

    var body: some View {
        Group {
            if let record {
                metadataSection(record)

                if let options = record.manifest.options, !options.isEmpty {
                    optionsSection(record: record, fields: options)
                }

                permissionsSection(record)
                if service != nil {
                    actionsSection(record)
                }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("plugin.unavailable.title")
                            .font(.headline)
                        Text("plugin.unavailable.detail \(pluginID)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .onAppear {
            reloadState()
        }
        .onReceive(Self.pluginsDidChangePublisher) { _ in
            reloadState()
        }
        .onDisappear {
            flushAllSecretDrafts()
        }
    }

    // MARK: Private

    private static let pluginsDidChangePublisher = NotificationCenter.default
        .publisher(for: .pluginsDidChange)
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()

    @Environment(\.locale) private var locale
    @State private var record: PluginRecord?
    @State private var disableAllPlugins = false
    @State private var optionValues: [String: PluginOptionValue] = [:]
    @State private var numberDrafts: [String: String] = [:]
    @State private var secretDrafts: [String: String] = [:]
    @State private var dirtySecretKeys: Set<String> = []
    @State private var optionErrors: [String: String] = [:]
    @State private var isValidating = false
    @State private var validationAlertTitle: LocalizedStringResource = "service.configuration.validation_success"
    @State private var validationMessage = ""
    @State private var isValidationAlertPresented = false
    @State private var isShowingPluginManager = false

    private let pluginID: String
    private let service: PluginQueryService?
    private let pluginManager: PluginManager

    @ViewBuilder
    private func metadataSection(_ record: PluginRecord) -> some View {
        Section {
            HStack(spacing: 12) {
                ServiceIconView(
                    icon: pluginManager.serviceIcon(for: record.id),
                    iconSize: 28,
                    containerSize: 32
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: record.manifest.primaryService?.name ?? record.manifest.name)
                            .font(.headline)

                        Text(verbatim: "v\(record.manifest.version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if record.isDevelopmentFolder {
                            PluginBadge(titleKey: "plugin.status.dev_folder", tint: .purple)
                        }

                        PluginCapabilityBadges(manifest: record.manifest)
                    }

                    HStack(spacing: 6) {
                        if let author = record.manifest.author {
                            if let urlString = author.url, let url = URL(string: urlString) {
                                Link(author.name, destination: url)
                                    .font(.subheadline)
                            } else {
                                Text(verbatim: author.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Text(verbatim: record.id)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 8)
            }
            .padding(.vertical, 2)

            if let description = record.manifest.description, !description.isEmpty {
                Text(verbatim: description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if disableAllPlugins {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemSymbol: .exclamationmarkTriangleFill)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text("plugin.manager.all_disabled.banner")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func optionsSection(record: PluginRecord, fields: [PluginOptionField]) -> some View {
        Section("plugin.options.section.configuration") {
            ForEach(fields) { field in
                optionControl(for: field, pluginID: record.id)
            }
        }
    }

    @ViewBuilder
    private func optionControl(for field: PluginOptionField, pluginID: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch field.type {
            case .text:
                TextField(
                    fieldLabel(for: field),
                    text: stringBinding(for: field, pluginID: pluginID),
                    prompt: field.placeholder.map { Text(verbatim: $0) }
                )

            case .secret:
                HStack(spacing: 8) {
                    SecureTextField(
                        title: LocalizedStringKey(stringLiteral: fieldLabel(for: field)),
                        placeholder: field.placeholder
                            ?? I18nHelper.localizedString("plugin.options.secret.placeholder"),
                        text: secretBinding(for: field, pluginID: pluginID)
                    )
                    .onSubmit {
                        persistSecret(for: field, pluginID: pluginID)
                    }

                    if pluginManager.hasSecret(key: field.key, pluginID: pluginID) {
                        Button("plugin.options.secret.clear") {
                            secretDrafts[field.key] = ""
                            dirtySecretKeys.insert(field.key)
                            persistSecret(for: field, pluginID: pluginID)
                        }
                        .controlSize(.small)
                    }
                }

            case .boolean:
                Toggle(isOn: boolBinding(for: field, pluginID: pluginID)) {
                    Text(verbatim: fieldLabel(for: field))
                }

            case .select:
                Picker(
                    fieldLabel(for: field),
                    selection: selectBinding(for: field, pluginID: pluginID)
                ) {
                    ForEach(field.options ?? [], id: \.value) { choice in
                        Text(verbatim: choice.label).tag(choice.value)
                    }
                }

            case .number:
                HStack(spacing: 8) {
                    TextField(
                        fieldLabel(for: field),
                        text: numberDraftBinding(for: field, pluginID: pluginID),
                        prompt: field.placeholder.map { Text(verbatim: $0) }
                    )
                    .onSubmit {
                        commitNumberDraft(for: field, pluginID: pluginID)
                    }

                    if let step = field.step, step > 0 {
                        Stepper(
                            value: numberStepperBinding(for: field, pluginID: pluginID),
                            in: (field.min ?? -Double.greatestFiniteMagnitude) ...
                                (field.max ?? Double.greatestFiniteMagnitude),
                            step: step
                        ) {
                            EmptyView()
                        }
                        .labelsHidden()
                    }
                }

            case .textarea:
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: fieldLabel(for: field))

                    TextEditorWithPlaceholder(
                        text: stringBinding(for: field, pluginID: pluginID),
                        placeholder: field.placeholder.map { LocalizedStringKey(stringLiteral: $0) }
                    )
                    .padding(.horizontal, 3)
                    .padding(.vertical, 5)
                    .font(.body)
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .background(Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                    )
                    .frame(minHeight: 72, maxHeight: 120)
                }
            }

            if let description = field.description, !description.isEmpty {
                Text(verbatim: description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorText = optionErrors[field.key], !errorText.isEmpty {
                Text(verbatim: errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func permissionsSection(_ record: PluginRecord) -> some View {
        let allowsNetwork = record.manifest.allowsNetwork
        let secretPermissions = record.manifest.permissions?.secrets
        let actions = record.manifest.actions ?? []

        Section("plugin.options.section.permissions") {
            if allowsNetwork {
                PluginNetworkAccessRow()
            } else {
                Text("plugin.install.permissions.none")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if let signing = secretPermissions?.signing, !signing.isEmpty {
                HStack(spacing: 6) {
                    PluginBadge(titleKey: "plugin.permissions.signing.badge", tint: .green)
                    Text(verbatim: signing.map(\.displayName).joined(separator: ", "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if secretPermissions?.allowDirectRead == true {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemSymbol: .exclamationmarkShieldFill)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text("plugin.permissions.direct_secret_read.active")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            PluginExtendedPermissionsRows(manifest: record.manifest)

            if !actions.isEmpty {
                PluginActionsListView(actions: actions)
            }
        }
    }

    @ViewBuilder
    private func actionsSection(_ record: PluginRecord) -> some View {
        Section {
            HStack {
                Button("plugin.manager.open_button") {
                    isShowingPluginManager = true
                }

                Spacer()

                Button {
                    validatePlugin()
                } label: {
                    if isValidating {
                        ProgressView()
                            .controlSize(.small)
                            .progressViewStyle(.circular)
                    } else {
                        Text("service.cli.verify")
                    }
                }
                .disabled(isValidating || !record.enabled || disableAllPlugins)
            }
        }
        .sheet(isPresented: $isShowingPluginManager, onDismiss: {
            reloadState()
        }) {
            PluginManagerView(pluginManager: pluginManager)
                .environment(\.locale, locale)
        }
        .alert(
            I18nHelper.localizedString(validationAlertTitle),
            isPresented: $isValidationAlertPresented
        ) {
            Button(I18nHelper.localizedString("common.ok")) {
                isValidationAlertPresented = false
            }
        } message: {
            Text(validationMessage.prefix(1000))
        }
    }
}

// MARK: - Option Bindings & Validation

extension PluginOptionsView {
    private func fieldLabel(for field: PluginOptionField) -> String {
        field.isRequired ? "\(field.title) *" : field.title
    }

    private func reloadState() {
        disableAllPlugins = pluginManager.disableAllPlugins
        record = pluginManager.plugin(id: pluginID)
        guard let record else { return }

        let resolved = pluginManager.options(for: record.id)
        optionValues = resolved

        for field in record.manifest.options ?? [] {
            switch field.type {
            case .number:
                if numberDrafts[field.key] == nil {
                    if let num = resolved[field.key]?.numberValue ?? field.defaultValue?.numberValue {
                        numberDrafts[field.key] = formatNumber(num)
                    } else {
                        numberDrafts[field.key] = ""
                    }
                }
            case .secret:
                if !dirtySecretKeys.contains(field.key), secretDrafts[field.key] == nil {
                    do {
                        secretDrafts[field.key] = try pluginManager.secretStore.secret(
                            pluginID: record.id,
                            key: field.key
                        ) ?? ""
                        optionErrors[field.key] = nil
                    } catch {
                        // Surface Keychain read failure without substituting "" or marking dirty.
                        optionErrors[field.key] = error.localizedDescription
                    }
                }
            default:
                break
            }
        }
    }

    private func stringBinding(for field: PluginOptionField, pluginID: String) -> Binding<String> {
        Binding(
            get: {
                optionValues[field.key]?.stringValue ?? field.defaultValue?.stringValue ?? ""
            },
            set: { newValue in
                optionValues[field.key] = .string(newValue)
                do {
                    try pluginManager.setOption(.string(newValue), key: field.key, pluginID: pluginID)
                    optionErrors[field.key] = nil
                } catch {
                    optionErrors[field.key] = error.localizedDescription
                }
            }
        )
    }

    private func boolBinding(for field: PluginOptionField, pluginID: String) -> Binding<Bool> {
        Binding(
            get: {
                optionValues[field.key]?.boolValue ?? field.defaultValue?.boolValue ?? false
            },
            set: { newValue in
                optionValues[field.key] = .bool(newValue)
                do {
                    try pluginManager.setOption(.bool(newValue), key: field.key, pluginID: pluginID)
                    optionErrors[field.key] = nil
                } catch {
                    optionErrors[field.key] = error.localizedDescription
                }
            }
        )
    }

    private func selectBinding(for field: PluginOptionField, pluginID: String) -> Binding<String> {
        Binding(
            get: {
                optionValues[field.key]?.stringValue
                    ?? field.defaultValue?.stringValue
                    ?? field.options?.first?.value
                    ?? ""
            },
            set: { newValue in
                optionValues[field.key] = .string(newValue)
                do {
                    try pluginManager.setOption(.string(newValue), key: field.key, pluginID: pluginID)
                    optionErrors[field.key] = nil
                } catch {
                    optionErrors[field.key] = error.localizedDescription
                }
            }
        )
    }

    private func numberDraftBinding(for field: PluginOptionField, pluginID: String) -> Binding<String> {
        Binding(
            get: { numberDrafts[field.key] ?? "" },
            set: { newValue in
                numberDrafts[field.key] = newValue
                commitNumberDraft(for: field, pluginID: pluginID)
            }
        )
    }

    private func numberStepperBinding(for field: PluginOptionField, pluginID: String) -> Binding<Double> {
        Binding(
            get: {
                optionValues[field.key]?.numberValue
                    ?? field.defaultValue?.numberValue
                    ?? field.min
                    ?? 0
            },
            set: { newValue in
                let formatted = formatNumber(newValue)
                numberDrafts[field.key] = formatted
                optionValues[field.key] = .number(newValue)
                do {
                    try pluginManager.setOption(.number(newValue), key: field.key, pluginID: pluginID)
                    optionErrors[field.key] = nil
                } catch {
                    optionErrors[field.key] = error.localizedDescription
                }
            }
        )
    }

    private func commitNumberDraft(for field: PluginOptionField, pluginID: String) {
        let trimmed = (numberDrafts[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            do {
                try pluginManager.setOption(nil, key: field.key, pluginID: pluginID)
                optionValues.removeValue(forKey: field.key)
                optionErrors[field.key] = nil
            } catch {
                optionErrors[field.key] = error.localizedDescription
            }
            return
        }
        guard let parsed = Double(trimmed) else {
            optionErrors[field.key] = I18nHelper.localizedString("plugin.options.number.invalid")
            return
        }
        do {
            try pluginManager.setOption(.number(parsed), key: field.key, pluginID: pluginID)
            optionValues[field.key] = .number(parsed)
            optionErrors[field.key] = nil
        } catch {
            optionErrors[field.key] = error.localizedDescription
        }
    }

    private func secretBinding(for field: PluginOptionField, pluginID: String) -> Binding<String> {
        Binding(
            get: { secretDrafts[field.key] ?? "" },
            set: { newValue in
                secretDrafts[field.key] = newValue
                dirtySecretKeys.insert(field.key)
                persistSecret(for: field, pluginID: pluginID)
            }
        )
    }

    private func persistSecret(for field: PluginOptionField, pluginID: String) {
        guard dirtySecretKeys.contains(field.key) else { return }
        let value = secretDrafts[field.key] ?? ""
        do {
            try pluginManager.setSecret(value.isEmpty ? nil : value, key: field.key, pluginID: pluginID)
            dirtySecretKeys.remove(field.key)
            optionErrors[field.key] = nil
        } catch {
            optionErrors[field.key] = error.localizedDescription
        }
    }

    private func flushAllSecretDrafts() {
        guard let record else { return }
        for field in record.manifest.secretOptionFields where dirtySecretKeys.contains(field.key) {
            persistSecret(for: field, pluginID: record.id)
        }
    }

    private func formatNumber(_ value: Double) -> String {
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0f", value)
        }
        return String(value)
    }

    private func validatePlugin() {
        guard let service, !isValidating else { return }
        flushAllSecretDrafts()
        isValidating = true

        Task {
            do {
                let result = await service.validate()
                if let error = result.error {
                    throw error
                }
                validationAlertTitle = "service.configuration.validation_success"
                validationMessage = result.validationMessage ?? result.translatedText ?? ""
            } catch {
                validationAlertTitle = "service.configuration.validation_fail"
                validationMessage = error.localizedDescription
            }
            isValidating = false
            isValidationAlertPresented = true
        }
    }
}
