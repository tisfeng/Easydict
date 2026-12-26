//
//  AnkiFieldMappingView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import SFSafeSymbols
import SwiftUI

struct AnkiFieldMappingView: View {
    // MARK: Internal

    @Binding var mappings: [AnkiFieldMapping]

    let mappingConfig: AnkiMappingConfig

    var body: some View {
        ForEach($mappings) { mapping in
            mappingControl(mapping)
        }
    }

    // MARK: Private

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

    private func removeMapping(id: UUID) {
        guard mappings.count > 1 else { return }
        mappings.removeAll { $0.id == id }
    }
}
