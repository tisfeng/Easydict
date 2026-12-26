//
//  HTTPServiceSettings.swift
//  Easydict
//
//  Created by choykarl on 2026/12/19.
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
                Button {
                    copy(id, for: .identifier)
                } label: {
                    copyLabel("setting.http.copy_id", for: .identifier)
                }
            }
            LabeledContent {
                Text(verbatim: example.url).textSelection(.enabled)
                Button {
                    copy(example.url, for: .address)
                } label: {
                    copyLabel("setting.http.copy_address", for: .address)
                }
            } label: {
                Text(verbatim: "POST")
            }
        } header: {
            HStack {
                Text("setting.http.api")
                Spacer()
                Menu {
                    Button("setting.http.json") { copy(example.json, for: .example) }
                    Button {
                        copy(example.curl(stream: false), for: .example)
                    } label: {
                        Text(verbatim: "cURL")
                    }
                    if example.isStream {
                        Button("setting.http.sse") { copy(example.curl(stream: true), for: .example) }
                    }
                } label: {
                    copyLabel("setting.http.examples", for: .example)
                }
                .fixedSize()
                Link("setting.http.guide", destination: guideURL)
            }
        } footer: {
            if !access.allowedServiceIDs.contains(id) {
                Text("setting.http.disabled")
            }
        }
        .task(id: copied?.id) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = nil }
        }
    }

    // MARK: Private

    private enum CopyTarget {
        case identifier, address, example
    }

    @ObservedObject private var access = HTTPTranslationAccess.shared
    @Environment(\.locale) private var locale
    @State private var copied: (target: CopyTarget, id: UUID)?

    private var guideURL: URL {
        let language = locale.language.languageCode?.identifier == "zh" ? "zh" : "en"
        return AppConstants.repoURL.appending(path: "blob/dev/docs/user-docs/\(language)/GUIDE.md")
    }

    private func copyLabel(_ title: LocalizedStringKey, for target: CopyTarget) -> some View {
        let didCopy = copied?.target == target
        // Reserve both widths so feedback never moves the value or adjacent controls.
        return ZStack {
            Text(title).opacity(didCopy ? 0 : 1)
            Text("setting.http.copied").opacity(didCopy ? 1 : 0)
        }
        .fixedSize()
    }

    private func copy(_ string: String, for target: CopyTarget) {
        string.copyToPasteboard()
        copied = (target, UUID())
    }
}
