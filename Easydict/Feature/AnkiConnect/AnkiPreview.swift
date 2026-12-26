//
//  AnkiPreview.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - AnkiPreview

/// Both sections are derived from the same translation and mapping snapshot.
struct AnkiPreview {
    let values: [AnkiVariablePreview]
    let fields: [AnkiFieldPreview]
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
