//
//  PluginManifestTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - PluginManifestTests

@Suite("Plugin Manifest & AppPathManager Paths")
struct PluginManifestTests {
    // MARK: Internal

    @Test("AppPathManager exposes plugin paths without creating directories on read")
    func testAppPathManagerPluginPathsAreSideEffectFree() throws {
        let baseTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-plugin-paths-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseTemp) }

        let manager = AppPathManager(
            bundleIdentifier: "com.izual.Easydict.test",
            applicationSupportBaseURL: baseTemp.appendingPathComponent("AppSupport", isDirectory: true),
            cachesBaseURL: baseTemp.appendingPathComponent("Caches", isDirectory: true)
        )

        let pluginID = "com.example.demo"
        let paths = [
            manager.pluginsDirectory,
            manager.pluginDirectory(for: pluginID),
            manager.pluginDataDirectory,
            manager.pluginDataDirectory(for: pluginID),
            manager.pluginOptionsFileURL(for: pluginID),
            manager.pluginRegistryDirectory,
            manager.pluginRegistryFileURL,
            manager.pluginCacheDirectory,
            manager.pluginLogsDirectory,
            manager.pluginLogFileURL(for: pluginID),
        ]

        #expect(manager.pluginsDirectory.path.hasSuffix("com.izual.Easydict.test/Plugins"))
        #expect(manager.pluginDataDirectory.path.hasSuffix("com.izual.Easydict.test/PluginData"))
        #expect(manager.pluginRegistryFileURL.path.hasSuffix("com.izual.Easydict.test/PluginRegistry/installed.json"))
        #expect(manager.pluginCacheDirectory.path.hasSuffix("com.izual.Easydict.test/cache/plugins"))
        #expect(manager.pluginLogFileURL(for: pluginID).path
            .hasSuffix("com.izual.Easydict.test/logs/plugins/com.example.demo.log"))

        for url in paths {
            #expect(!FileManager.default.fileExists(atPath: url.path), "Reading \(url.path) must not create it.")
        }
    }

    @Test("All three official example plugin manifests pass strict validation")
    func testOfficialExampleManifestsValidate() throws {
        let examplesRoot = try TestPluginEnvironment.examplesRootURL()
        for folder in ["uppercase", "dictionary", "custom-translator"] {
            let manifestURL = examplesRoot
                .appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent("manifest.json", isDirectory: false)
            let data = try Data(contentsOf: manifestURL)
            let manifest = try PluginManifestValidator.decodeAndValidate(from: data)
            #expect(manifest.manifestVersion == 1)
            #expect(manifest.apiVersion == 1)
            #expect(manifest.services.count == 1)
        }
    }

    @Test("Validator rejects invalid versions, IDs, service IDs with dot or hash, and unknown properties")
    func testManifestRejectsInvalidCoreFields() throws {
        // Wrong manifestVersion
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["manifestVersion": 2])
        }
        // Wrong apiVersion
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["apiVersion": 2])
        }
        // Uppercase or traversal plugin id
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["id": "Com.Example.Bad"])
        }
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["id": "com..example"])
        }
        // Service id containing '.' or '#'
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "services": [["id": "bad.service", "name": "Bad", "capabilities": ["translate"]]],
            ])
        }
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "services": [["id": "bad#service", "name": "Bad", "capabilities": ["translate"]]],
            ])
        }
        // Multiple services in Phase 1
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "services": [
                    ["id": "svc-1", "name": "One", "capabilities": ["translate"]],
                    ["id": "svc-2", "name": "Two", "capabilities": ["translate"]],
                ],
            ])
        }
        // Unknown root property
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["unexpectedField": true])
        }
        // Unsafe main & icon paths
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["main": "../escape.js"])
        }
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["main": "/etc/passwd.js"])
        }
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["icon": "icon.svg"])
        }
    }

    @Test("Validator enforces network scope rules, secrets signing/allowDirectRead, and option constraints")
    func testManifestPermissionsAndOptionsValidation() throws {
        // public-https must use https:// and non-loopback host
        let publicHTTPRule: [String: Any] = [
            "scope": "public-https",
            "origin": "http://api.example.com",
            "methods": ["POST"],
        ]
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "permissions": ["network": [publicHTTPRule]],
            ])
        }
        // loopback requires reason and explicit port for http://
        let loopbackNoReasonRule: [String: Any] = [
            "scope": "loopback",
            "origin": "http://127.0.0.1:11434",
            "methods": ["POST"],
        ]
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "permissions": ["network": [loopbackNoReasonRule]],
            ])
        }
        // Valid loopback & intranet rules with reasons pass
        let localManifest = try decodeManifest(overrides: [
            "permissions": [
                "network": [
                    [
                        "scope": "loopback",
                        "origin": "http://127.0.0.1:11434",
                        "methods": ["POST"],
                        "paths": ["/api/generate"],
                        "reason": "Connect to local Ollama server.",
                    ],
                    [
                        "scope": "intranet",
                        "origin": "http://192.168.1.50:9000",
                        "methods": ["POST"],
                        "reason": "Connect to company gateway.",
                    ],
                ],
                "secrets": [
                    "signing": ["hmac-sha256", "md5"],
                    "allowDirectRead": true,
                    "directReadReason": "Custom legacy signature format.",
                ],
            ],
        ])
        #expect(localManifest.requiresLoopbackOrIntranetPermission)
        #expect(localManifest.requiresDirectSecretRead)

        // allowDirectRead without directReadReason fails
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: [
                "permissions": [
                    "secrets": [
                        "allowDirectRead": true,
                    ],
                ],
            ])
        }

        // secret option with default fails
        let secretWithDefault: [String: Any] = [
            "key": "apiKey",
            "type": "secret",
            "title": "API Key",
            "default": "hardcoded-secret",
        ]
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["options": [secretWithDefault]])
        }

        // select option missing choices fails
        let selectWithoutChoices: [String: Any] = [
            "key": "mode",
            "type": "select",
            "title": "Mode",
        ]
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["options": [selectWithoutChoices]])
        }

        // number option with invalid bounds fails
        let numberInvalidBounds: [String: Any] = [
            "key": "limit",
            "type": "number",
            "title": "Limit",
            "min": 10,
            "max": 5,
        ]
        #expect(throws: PluginManifestValidationError.self) {
            try decodeManifest(overrides: ["options": [numberInvalidBounds]])
        }
    }

    // MARK: Private

    @discardableResult
    private func decodeManifest(overrides: [String: Any]) throws -> PluginManifest {
        var base: [String: Any] = [
            "manifestVersion": 1,
            "apiVersion": 1,
            "id": "com.example.valid-plugin",
            "name": "Valid Plugin",
            "version": "1.0.0",
            "main": "main.js",
            "services": [
                [
                    "id": "valid-service",
                    "name": "Valid Service",
                    "capabilities": ["translate"],
                ],
            ],
            "actions": [],
        ]
        for (key, value) in overrides {
            base[key] = value
        }
        let data = try JSONSerialization.data(withJSONObject: base)
        return try PluginManifestValidator.decodeAndValidate(from: data)
    }
}
