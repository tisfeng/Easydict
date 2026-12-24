//
//  StreamService+UpdateResult.swift
//  Easydict
//
//  Created by tisfeng on 2025/1/18.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

extension StreamService {
    /// Strip a provider stop token and surrounding quotes only after successful completion.
    private func getFinalResultText(_ text: String) -> String {
        var resultText = text.trim()

        // Remove last </s>, fix Groq model mixtral-8x7b-32768
        let stopFlag = "</s>"
        if !queryModel.queryText.hasSuffix(stopFlag), resultText.hasSuffix(stopFlag) {
            resultText = String(resultText.dropLast(stopFlag.count)).trim()
        }

        // Since it is more difficult to accurately remove redundant quotes in streaming, we wait until the end of the request to remove the quotes
        resultText = resultText.tryToRemoveQuotes().trim()

        return resultText
    }

    /// The caller holds the result lock for the active request, including terminal delivery.
    func updateResultText(
        _ text: String, queryType: QueryTextType, result: QueryResult, finished: Bool = false, error: Error? = nil
    ) {
        var visible = finished && error == nil ? getFinalResultText(text) : text.trim()
        if hideThinkTagContent { visible = visible.filterThinkTagContent().trim() }

        result.isStreamFinished = finished
        result.error = nil
        if let error {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                result.isLoading = false
            } else if !shouldIgnoreCompletionError(error, resultText: visible) {
                result.error = classifiedQueryError(from: error)
            }
        } else if finished, visible.isEmpty {
            result.error = QueryError(type: .noResult)
        }

        result.isDictionaryDefinition = queryType == .dictionary && result.error == nil
        // A hidden prefix or cancellation before visible text must not count as a translation.
        result.translatedResults = visible.isEmpty && result.error == nil ? nil : [visible]
    }

    private func shouldIgnoreCompletionError(_ error: Error, resultText: String) -> Bool {
        let contentLength = resultText.count
        let minContentLengthToSuppressError = 8
        guard contentLength >= minContentLengthToSuppressError else {
            logInfo(
                "Do not ignore stream completion error due to insufficient content. " +
                    "Content length: \(contentLength), error: \(error)"
            )
            return false
        }

        // This error can be wrapped by different layers, so we collect a compact context string
        // from the error itself, NSError metadata, and nested underlying errors.
        let lowercasedErrorContext = errorContextString(error).lowercased()

        let isContentTypeError = isContentTypeMismatchContext(lowercasedErrorContext)
        let isKnownMIME = lowercasedErrorContext.contains("text/plain")
            || lowercasedErrorContext.contains("application/json")
        let shouldSuppress = isContentTypeError && isKnownMIME

        if shouldSuppress {
            logInfo(
                "Ignore stream completion error with existing content due to content-type mismatch. " +
                    "Content length: \(contentLength), error: \(error)"
            )
        }

        return shouldSuppress
    }

    /// Build a user-friendly QueryError by classifying the Content-Type of the response.
    private func classifiedQueryError(from error: Error) -> QueryError {
        let context = errorContextString(error).lowercased()

        if isContentTypeMismatchContext(context) {
            if context.contains("text/html") {
                return QueryError(
                    type: .contentTypeMismatch,
                    message: I18nHelper.localizedString("error.content_type.html"),
                    errorDataMessage: I18nHelper.localizedString("error.content_type.html.suggestion")
                )
            }
            if context.contains("application/json") {
                return QueryError(
                    type: .contentTypeMismatch,
                    message: I18nHelper.localizedString("error.content_type.json"),
                    errorDataMessage: I18nHelper.localizedString("error.content_type.json.suggestion")
                )
            }
            return QueryError(
                type: .contentTypeMismatch,
                message: I18nHelper.localizedString("error.content_type.unknown"),
                errorDataMessage: I18nHelper.localizedString("error.content_type.unknown.suggestion")
            )
        }

        // queryError(from:) returns non-nil for a non-nil error; the fallback is defensive only.
        return QueryError.queryError(from: error) ?? QueryError(type: .api)
    }

    /// Shared check for Content-Type mismatch patterns across error detection paths.
    private func isContentTypeMismatchContext(_ context: String) -> Bool {
        context.contains("incorrectcontenttype(")
            || context.contains("incorrect content-type:")
            || context.contains("unacceptable content-type:")
    }

    private func errorContextString(_ error: Error) -> String {
        var parts = Set<String>()

        func collect(_ currentError: Error, depth: Int) {
            guard depth <= 2 else {
                return
            }

            let nsError = currentError as NSError
            parts.insert(String(describing: currentError))
            parts.insert(nsError.localizedDescription)

            if let failureReason = nsError.localizedFailureReason {
                parts.insert(failureReason)
            }

            if let recoverySuggestion = nsError.localizedRecoverySuggestion {
                parts.insert(recoverySuggestion)
            }

            if let debugDescription = nsError.userInfo[NSDebugDescriptionErrorKey] as? String {
                parts.insert(debugDescription)
            }

            if let responseData = nsError.userInfo["com.alamofire.serialization.response.error.data"] as? Data,
               let responseText = String(data: responseData, encoding: .utf8) {
                parts.insert(responseText)
            }

            if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                collect(underlyingError, depth: depth + 1)
            }
        }

        collect(error, depth: 0)
        return parts.joined(separator: " | ")
    }
}
