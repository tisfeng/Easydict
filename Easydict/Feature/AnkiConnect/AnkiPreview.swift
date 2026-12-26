//
//  AnkiPreview.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - AnkiPreview

/// Both sections are derived from the same translation and mapping snapshot.
struct AnkiPreview {
    // MARK: Internal

    let values: [AnkiVariablePreview]
    let fields: [AnkiFieldPreview]

    /// Read the exported fragment as text without loading resources or interpreting escaped tags twice.
    static func displayText(fromHTML html: String) -> String {
        guard html.contains("<") || html.contains("&") else { return html }
        let fragment = MDictMarkup.exportFragment(inlineDictionaryEntries(in: html))
        guard let document = try? XMLDocument(
                  xmlString: "<html><body>\(fragment)</body></html>",
                  options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]
              ),
              let body = try? document.nodes(forXPath: "//body").first else {
            return MDictMarkup.rewrite(fragment) { $0.name == "br" ? "\n" : "" }
        }

        var text = ""
        func append(_ node: XMLNode) {
            if node.kind == .text {
                text += node.stringValue ?? ""
                return
            }
            if node.name == "br" {
                text += "\n"
                return
            }
            let block = blockElements.contains(node.name ?? "")
            if block, !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            node.children?.forEach(append)
            if block, !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        }
        append(body)
        return text.trim()
    }

    // MARK: Private

    private static let blockElements: Set<String> = [
        "div", "p", "hr", "li", "dt", "dd", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "tr",
    ]

    /// DictionaryHTMLRenderer stores each entry in an XML-escaped srcdoc attribute.
    private static func inlineDictionaryEntries(in html: String) -> String {
        guard html.contains("srcdoc") else { return html }
        return MDictMarkup.rewrite(html) { element in
            guard element.name == "iframe", let entry = element["srcdoc"] else { return nil }
            return entry.unescapedXMLString()
                .replacingOccurrences(of: #"<\?xml\s[^>]*\?>"#, with: "", options: .regularExpression)
        }
    }
}

// MARK: - AnkiPreviewQuery

@MainActor
enum AnkiPreviewQuery {
    // MARK: Internal

    static func query(text: String, serviceID: String) async throws -> QueryResult {
        guard let service = QueryServiceFactory.shared.service(withTypeId: serviceID) else {
            let message = I18nHelper.localizedString("anki.connect.preview_unsupported_service")
            throw QueryError(type: .unsupportedServiceType, message: message)
        }

        let model = QueryModel()
        model.inputText = text
        let detectedModel = try await LanguageDetector(model: model).detectText(text)
        do {
            return try await service.startQuery(detectedModel)
        } catch let error as QueryError where error.type == .noResult {
            return emptyResult(text: text, model: detectedModel, serviceID: serviceID)
        }
    }

    // MARK: Private

    private static func emptyResult(text: String, model: QueryModel, serviceID: String) -> QueryResult {
        let result = QueryResult()
        result.queryModel = model
        result.queryText = model.queryText.isEmpty ? text : model.queryText
        result.serviceTypeWithUniqueIdentifier = serviceID
        result.from = model.queryFromLanguage
        result.to = model.queryTargetLanguage
        return result
    }
}
