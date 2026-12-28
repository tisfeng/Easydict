//
//  AnkiPreviewView.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI

struct AnkiPreviewView: View {
    // MARK: Internal

    let preview: AnkiPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !preview.fields.isEmpty {
                previewRenderedFieldsSection(preview.fields)
                Divider()
            }

            previewVariablesSection(preview.values)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor), lineWidth: 1)
        )
    }

    // MARK: Private

    private func previewVariablesSection(_ values: [AnkiVariablePreview]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("setting.advance.anki_preview_variables")
                .font(.headline)
            ForEach(values) { value in
                previewRow(
                    title: value.field.templateToken,
                    subtitle: Text(value.field.localizedTitle),
                    value: value.value,
                    isHTML: value.isHTML
                )
            }
        }
    }

    private func previewRenderedFieldsSection(_ fields: [AnkiFieldPreview]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("setting.advance.anki_preview_rendered_fields")
                .font(.headline)
            ForEach(fields) { field in
                previewRow(
                    title: field.ankiField,
                    subtitle: Text(verbatim: field.template),
                    value: field.value,
                    isHTML: true
                )
            }
        }
    }

    @ViewBuilder
    private func previewRow(title: String, subtitle: Text, value: String, isHTML: Bool) -> some View {
        let label = VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .font(.callout.weight(.medium))
            subtitle
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        if isHTML, !value.trim().isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                label
                AnkiHTMLPreview(html: value)
                    .id(value)
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                label.frame(width: 144, alignment: .leading)
                Text(verbatim: displayPreviewText(value))
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func displayPreviewText(_ text: String) -> String {
        let value = text.trim()
        return value.isEmpty ? I18nHelper.localizedString("setting.advance.anki_preview_empty") : value
    }
}
