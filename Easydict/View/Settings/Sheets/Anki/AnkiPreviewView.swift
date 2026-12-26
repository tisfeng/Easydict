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

    // MARK: Private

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

    private func displayPreviewText(_ text: String) -> String {
        let value = text.trim()
        return value.isEmpty ? I18nHelper.localizedString("setting.advance.anki_preview_empty") : value
    }
}
