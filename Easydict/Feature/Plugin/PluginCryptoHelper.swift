//
//  PluginCryptoHelper.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import CryptoKit
import Foundation

// MARK: - PluginCryptoHelper

/// Host-side cryptographic digest and HMAC signing helper so plugins can sign API requests
/// without exposing raw secret keys to the JavaScript sandbox.
enum PluginCryptoHelper {
    // MARK: Internal

    static func compute(
        _ request: PluginCryptoRequest,
        credentialStore: PluginCredentialStore,
        secretStore: PluginSecretStoring? = nil
    ) throws
        -> PluginCryptoResponse {
        let inputData = try resolveInputData(
            for: request,
            credentialStore: credentialStore,
            secretStore: secretStore
        )

        let algorithm = request.algorithm.lowercased()
        let digestData: Data

        switch algorithm {
        case "sha256":
            digestData = Data(SHA256.hash(data: inputData))
        case "md5":
            digestData = Data(Insecure.MD5.hash(data: inputData))
        case "hmac-sha256":
            let keyData = try resolveKeyData(for: request, credentialStore: credentialStore, secretStore: secretStore)
            let code = HMAC<SHA256>.authenticationCode(for: inputData, using: SymmetricKey(data: keyData))
            digestData = Data(code)
        default:
            throw PluginError(code: .cryptoError, message: "Unsupported crypto algorithm: \(request.algorithm)")
        }

        let encoded: String
        switch request.outputEncoding.lowercased() {
        case "hex":
            encoded = digestData.map { String(format: "%02x", $0) }.joined()
        case "base64":
            encoded = digestData.base64EncodedString()
        default:
            throw PluginError(code: .cryptoError, message: "Unsupported output encoding: \(request.outputEncoding)")
        }

        return PluginCryptoResponse(digest: encoded)
    }

    // MARK: Private

    private static func resolveInputData(
        for request: PluginCryptoRequest,
        credentialStore: PluginCredentialStore,
        secretStore: PluginSecretStoring?
    ) throws
        -> Data {
        if let inputParts = request.inputParts {
            var assembled = Data()
            for part in inputParts {
                switch part {
                case let .text(text):
                    assembled.append(Data(text.utf8))
                case let .secretRef(key):
                    let secretValue = try resolveSecretString(
                        pluginID: request.pluginID,
                        key: key,
                        credentialStore: credentialStore,
                        secretStore: secretStore
                    )
                    assembled.append(Data(secretValue.utf8))
                }
            }
            return assembled
        }

        guard let inputData = Data(base64Encoded: request.dataBase64) else {
            throw PluginError(code: .cryptoError, message: "Invalid base64 input data for crypto operation.")
        }
        return inputData
    }

    private static func resolveSecretString(
        pluginID: String,
        key: String,
        credentialStore: PluginCredentialStore,
        secretStore: PluginSecretStoring?
    ) throws
        -> String {
        if let credential = credentialStore.credential(
            pluginID: pluginID,
            credentialID: key
        ) {
            switch credential {
            case let .secret(value):
                return value
            case let .bearer(token, _):
                return token
            case let .header(_, value, _), let .query(_, value, _):
                return value
            }
        }
        if let secretStore,
           let secretValue = try secretStore.secret(pluginID: pluginID, key: key) {
            return secretValue
        }
        throw PluginError(
            code: .cryptoError,
            message: "Signing credential '\(key)' not found."
        )
    }

    private static func resolveKeyData(
        for request: PluginCryptoRequest,
        credentialStore: PluginCredentialStore,
        secretStore: PluginSecretStoring?
    ) throws
        -> Data {
        if let keyCredentialID = request.keyCredentialID {
            let value = try resolveSecretString(
                pluginID: request.pluginID,
                key: keyCredentialID,
                credentialStore: credentialStore,
                secretStore: secretStore
            )
            return Data(value.utf8)
        }

        if let keyUTF8 = request.keyUTF8 {
            return Data(keyUTF8.utf8)
        }

        throw PluginError(code: .cryptoError, message: "HMAC operation requires either keyCredentialID or key.")
    }
}
