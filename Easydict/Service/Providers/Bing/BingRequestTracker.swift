//
//  BingRequestTracker.swift
//  Easydict
//
//  Created by tisfeng on 2025/11/28.
//  Copyright © 2025 izual. All rights reserved.
//

import Alamofire
import Foundation

/// Owns the requests belonging to the current Bing operation.
/// Swap ownership under the lock, then cancel outside it to allow callbacks to reenter.
final class BingRequestTracker {
    // MARK: Lifecycle

    init(session: Session) {
        self.session = session
    }

    // MARK: Internal

    @discardableResult
    func begin(_ id: UUID = UUID()) -> UUID {
        replaceCurrent(with: id)
        return id
    }

    func cancelAll() {
        replaceCurrent(with: nil)
    }

    func isCurrent(_ id: UUID) -> Bool {
        activeRequestLock.lock()
        defer { activeRequestLock.unlock() }
        return translationID == id
    }

    @discardableResult
    func request(
        url: String,
        method: HTTPMethod,
        parameters: Parameters? = nil,
        headers: HTTPHeaders,
        requestID: UUID
    )
        -> DataRequest? {
        activeRequestLock.lock()
        defer { activeRequestLock.unlock() }
        guard translationID == requestID else { return nil }
        let encoding: ParameterEncoding = method == .get ? URLEncoding.default : URLEncoding.httpBody
        let request = session.request(
            url,
            method: method,
            parameters: parameters,
            encoding: encoding,
            headers: headers,
            requestModifier: { request in
                request.timeoutInterval = AppConstants.networkTimeoutInterval
            }
        )
        .validate(statusCode: 200 ..< 300)

        activeRequests.append(request)
        return request
    }

    func untrack(_ request: Request) {
        activeRequestLock.lock()
        activeRequests.removeAll { trackedRequest in
            trackedRequest.id == request.id
        }
        activeRequestLock.unlock()
    }

    // MARK: Private

    private var translationID: UUID?
    private let session: Session
    private let activeRequestLock = NSLock()
    private var activeRequests: [Request] = []

    private func replaceCurrent(with id: UUID?) {
        let requests = activeRequestLock.withLock {
            let previous = activeRequests
            activeRequests.removeAll()
            translationID = id
            return previous
        }
        requests.forEach { $0.cancel() }
    }
}
