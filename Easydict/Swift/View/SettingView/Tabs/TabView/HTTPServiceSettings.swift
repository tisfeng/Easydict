//
//  HTTPServiceSettings.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

// MARK: - HTTPAccessNotice

struct HTTPAccessNotice: View {
    // MARK: Internal

    var body: some View {
        Group {
            if access.needsReset {
                Text("setting.http.invalid")
            } else if access.addedServiceIDs.isEmpty {
                Text("setting.http.add_services")
            } else if access.allowedServiceIDs.isEmpty {
                Text("setting.http.empty")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Private

    @ObservedObject private var access = HTTPTranslationAccess.shared
}

// MARK: - HTTPServiceList

struct HTTPServiceList: View {
    // MARK: Internal

    @Binding var selection: QueryService?

    var body: some View {
        List(selection: Binding(get: { selectedID }, set: select)) {
            ForEach(access.addedServiceIDs, id: \.self) { id in
                if let item = serviceItem(id) {
                    ServiceItemView(
                        item: item, isSelected: id == selectedID, isHTTP: true
                    ) {
                        access.setAllowed(!item.enabled, for: id)
                    }
                    .tag(id)
                }
            }
        }
        .listStyle(.plain)
        .borderedCard()
        .onAppear { restoreSelection() }
        .onChange(of: access.addedServiceIDs) { _ in restoreSelection() }

        if access.needsReset {
            Button("setting.http.reset") { access.resetInvalidRecord() }
        } else {
            ServiceListControls(
                canRemove: selectedID != nil,
                availableItems: {
                    access.serviceIDs.filter { !access.addedServiceIDs.contains($0) }.compactMap(serviceItem)
                },
                addServices: { items in
                    access.addServices(items.map(\.id))
                    select(items.last?.id)
                },
                removeAction: {
                    if let selectedID { access.removeService(selectedID) }
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            if selection != nil { HTTPAccessNotice() }
        }
        Text("setting.http.warning")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Private

    @ObservedObject private var access = HTTPTranslationAccess.shared

    private var selectedID: String? { selection?.serviceTypeWithUniqueIdentifier() }

    private func serviceItem(_ id: String) -> ServiceListItem? {
        guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: id) else { return nil }
        return ServiceListItem(
            id: id, type: metadata.serviceType, name: metadata.title,
            enabled: access.allowedServiceIDs.contains(id),
            requirement: metadata.apiKeyRequirement, isStream: metadata.isStream, createsNewInstance: false
        )
    }

    private func restoreSelection() {
        if let selectedID, access.addedServiceIDs.contains(selectedID) { return }
        if let first = access.addedServiceIDs.first {
            select(first)
        } else {
            selection = nil
        }
    }

    private func select(_ id: String?) {
        guard let id, id != selectedID, access.addedServiceIDs.contains(id) else { return }
        selection = QueryServiceFactory.shared.service(withTypeId: id)
    }
}

// MARK: - HTTPRequestSection

struct HTTPRequestSection: View {
    // MARK: Internal

    let service: QueryService
    let address: String

    var body: some View {
        let id = service.serviceTypeWithUniqueIdentifier()
        let example = HTTPTranslationExample(address: address, serviceID: id, isStream: service is StreamService)
        Section {
            LabeledContent("setting.http.identifier") {
                Text(verbatim: id).textSelection(.enabled)
                Button("setting.http.copy_id") { copy(id) }
            }
            LabeledContent {
                Text(verbatim: example.url).textSelection(.enabled)
            } label: {
                Text(verbatim: "POST")
            }
            LabeledContent("setting.http.response") {
                Text(verbatim: "translatedText").textSelection(.enabled)
            }
            HStack {
                Button("setting.http.copy_address") { copy(example.url) }
                Menu("setting.http.examples") {
                    Button("setting.http.json") { copy(example.json) }
                    Button {
                        copy(example.curl(stream: false))
                    } label: {
                        Text(verbatim: "cURL")
                    }
                    if example.isStream {
                        Button("setting.http.sse") { copy(example.curl(stream: true)) }
                    }
                }
                .fixedSize()
                Link("setting.http.guide", destination: guideURL)
                Spacer()
                if copied != nil {
                    Text("setting.http.copied")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            if service.serviceType() == .customOpenAI {
                CustomServiceInstanceName(id: id)
            } else {
                Text(verbatim: service.name())
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !access.allowedServiceIDs.contains(id) {
                    Text("setting.http.disabled")
                }
                Text("setting.http.shared")
            }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
    }

    // MARK: Private

    @ObservedObject private var access = HTTPTranslationAccess.shared
    @Environment(\.locale) private var locale
    @State private var copied: UUID?

    private var guideURL: URL {
        let language = locale.language.languageCode?.identifier == "zh" ? "zh" : "en"
        return AppConstants.repoURL.appending(path: "blob/dev/docs/user-docs/\(language)/GUIDE.md")
    }

    private func copy(_ string: String) {
        string.copyToPasteboard()
        copied = UUID()
    }
}
