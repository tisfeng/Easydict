//
//  AnkiConnectClient.swift
//  Easydict
//
//  Created by leexiaobu on 2026/6/29.
//  Copyright © 2026 izual. All rights reserved.
//

import Alamofire
import CoreFoundation
import Defaults
import Foundation
import SFSafeSymbols

// MARK: - AnkiConnectClient

/// Sends dictionary lookup results to a local Anki Connect server.
/// The client supports one note action with configurable endpoint, deck, model,
/// and field mappings so users can choose which Easydict data lands in each
/// Anki note field.
final class AnkiConnectClient {
    // MARK: Lifecycle

    private init() {}

    // MARK: Internal

    static let shared = AnkiConnectClient()

    static var addNoteButtonSymbolName: String {
        SFSymbol.plusRectangleOnRectangle.rawValue
    }

    func addNote(with result: QueryResult, completion: @escaping (Bool, String) -> ()) {
        guard Defaults[.enableAnkiConnect] else {
            completion(false, NSLocalizedString("anki.connect.disabled", comment: ""))
            return
        }

        guard let endpoint = configuredEndpoint(completion: completion) else {
            return
        }

        let mappings = configuredMappings()
        let fields = mappings.map { $0.ankiField.trim() }
        let templates = mappings.map { $0.template.trim() }
        guard !Defaults[.ankiConnectDeck].trim().isEmpty,
              !Defaults[.ankiConnectModel].trim().isEmpty,
              !mappings.isEmpty,
              fields.allSatisfy({ !$0.isEmpty }),
              templates.allSatisfy({ !$0.isEmpty })
        else {
            completion(false, NSLocalizedString("anki.connect.incomplete_configuration", comment: ""))
            return
        }

        guard Set(fields).count == fields.count else {
            completion(false, NSLocalizedString("anki.connect.duplicate_fields", comment: ""))
            return
        }

        let note = notePayload(from: result, mappings: mappings)
        let requestBody: [String: Any] = [
            "action": "addNote",
            "version": 6,
            "params": [
                "note": note,
            ],
        ]

        logInfo(
            "AnkiConnect addNote request deck=\(Defaults[.ankiConnectDeck].trim()), "
                + "model=\(Defaults[.ankiConnectModel].trim()), "
                + "fields=\(fields)"
        )

        performRequest(endpoint: endpoint, body: requestBody, action: .addNote) { success, object, message in
            if success {
                logInfo("AnkiConnect addNote success result=\(String(describing: object?["result"]))")
            } else {
                logError("AnkiConnect addNote failed: \(message)")
            }
            completion(success, message)
        }
    }

    func fetchModelFieldNames(completion: @escaping (Bool, [String], String) -> ()) {
        guard let endpoint = configuredEndpoint(completion: { success, message in
            completion(success, [], message)
        }) else {
            return
        }

        let modelName = Defaults[.ankiConnectModel].trim()
        guard !modelName.isEmpty else {
            completion(false, [], NSLocalizedString("anki.connect.incomplete_configuration", comment: ""))
            return
        }

        let requestBody: [String: Any] = [
            "action": "modelFieldNames",
            "version": 6,
            "params": [
                "modelName": modelName,
            ],
        ]

        logInfo("AnkiConnect modelFieldNames request model=\(modelName)")

        performRequest(endpoint: endpoint, body: requestBody, action: .modelFieldNames) { success, object, message in
            guard success else {
                logError("AnkiConnect modelFieldNames failed: \(message)")
                completion(false, [], message)
                return
            }

            guard let fields = object?["result"] as? [String] else {
                let message = NSLocalizedString("anki.connect.invalid_response", comment: "")
                logError("AnkiConnect modelFieldNames invalid response")
                completion(false, [], message)
                return
            }

            logInfo("AnkiConnect modelFieldNames success fields=\(fields)")
            completion(true, fields, NSLocalizedString("anki.connect.fields_loaded", comment: ""))
        }
    }

    // MARK: Private

    private enum Action {
        case addNote
        case modelFieldNames
    }

    private static func parseResponse(_ data: Data, action: Action) -> (Bool, [String: Any]?, String) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, nil, NSLocalizedString("anki.connect.invalid_response", comment: ""))
        }

        guard let error = object["error"] else {
            return (false, object, NSLocalizedString("anki.connect.invalid_response", comment: ""))
        }
        if !(error is NSNull) {
            return (false, object, "\(error)")
        }

        guard let result = object["result"], !(result is NSNull) else {
            return (false, object, NSLocalizedString("anki.connect.invalid_response", comment: ""))
        }

        switch action {
        case .addNote:
            guard let noteID = result as? NSNumber,
                  CFGetTypeID(noteID) != CFBooleanGetTypeID(),
                  noteID.doubleValue.isFinite,
                  noteID.doubleValue > 0,
                  noteID.doubleValue.rounded(.towardZero) == noteID.doubleValue
            else {
                return (false, object, NSLocalizedString("anki.connect.invalid_response", comment: ""))
            }
        case .modelFieldNames:
            guard result is [String] else {
                return (false, object, NSLocalizedString("anki.connect.invalid_response", comment: ""))
            }
        }

        return (true, object, NSLocalizedString("anki.connect.added", comment: ""))
    }

    private func configuredEndpoint(completion: (Bool, String) -> ()) -> URL? {
        guard let endpoint = URL(string: Defaults[.ankiConnectEndpoint]) else {
            completion(false, NSLocalizedString("anki.connect.invalid_endpoint", comment: ""))
            return nil
        }

        return endpoint
    }

    private func performRequest(
        endpoint: URL,
        body: [String: Any],
        action: Action,
        completion: @escaping (Bool, [String: Any]?, String) -> ()
    ) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(false, nil, error.localizedDescription)
            return
        }

        Task {
            do {
                let data = try await AF.request(request)
                    .validate()
                    .serializingData(automaticallyCancelling: true)
                    .value
                let response = Self.parseResponse(data, action: action)
                DispatchQueue.main.async {
                    completion(response.0, response.1, response.2)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, nil, error.localizedDescription)
                }
            }
        }
    }

    private func configuredMappings() -> [AnkiFieldMapping] {
        let mappings = Defaults[.ankiConnectFieldMappings]
        if !mappings.isEmpty {
            return mappings
        }

        return AnkiFieldMapping.defaultMappings(
            frontFallback: Defaults[.ankiConnectFrontField],
            backFallback: Defaults[.ankiConnectBackField]
        )
    }

    private func notePayload(from result: QueryResult, mappings: [AnkiFieldMapping]) -> [String: Any] {
        let fields = AnkiTemplateRenderer.renderedFields(from: result, mappings: mappings)

        return [
            "deckName": Defaults[.ankiConnectDeck].trim(),
            "modelName": Defaults[.ankiConnectModel].trim(),
            "fields": fields,
            "options": [
                "allowDuplicate": false,
            ],
            "tags": ["easydict"],
        ]
    }
}
