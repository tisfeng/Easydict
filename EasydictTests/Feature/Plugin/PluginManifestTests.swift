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

    @Test("Validator enforces boolean network permission, secrets signing/allowDirectRead, and option constraints")
    func testManifestPermissionsAndOptionsValidation() throws {
        let localManifest = try decodeManifest(overrides: [
            "permissions": [
                "network": true,
                "secrets": [
                    "signing": ["hmac-sha256", "md5"],
                    "allowDirectRead": true,
                    "directReadReason": "Custom legacy signature format.",
                ],
            ],
        ])
        #expect(localManifest.allowsNetwork)
        #expect(localManifest.requiresDirectSecretRead)

        let legacy = try decodeManifest(overrides: [
            "permissions": [
                "services": ["google"],
                "secrets": ["allowDirectRead": false, "directReadReason": " "],
            ],
        ])
        let restored = try JSONDecoder().decode(PluginPermissions.self, from: JSONEncoder().encode(legacy.permissions))
        #expect(restored.allowsService("google"))
        #expect(!restored.allowsService("DeepL"))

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

    @Test("Select default fallback, incompatible minAppVersion reload blocking, and offline audio stripping")
    func testSelectDefaultCompatibilityAndAudioPolicy() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let selectManifest = PluginManifest(
            id: "com.example.select-default",
            name: "Select Default",
            version: "1.0.0",
            main: "main.js",
            services: [PluginServiceDefinition(id: "s", name: "S", capabilities: [.translate])],
            options: [
                PluginOptionField(
                    key: "model",
                    type: .select,
                    title: "Model",
                    options: [
                        PluginSelectChoice(value: "fast", label: "Fast"),
                        PluginSelectChoice(value: "pro", label: "Pro"),
                    ]
                ),
            ]
        )
        #expect(env.manager.optionsStore.resolvedOptions(for: selectManifest)["model"] == .string("fast"))

        let devDir = env.root.appendingPathComponent("compat-dev", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        let v1 = """
        {
          "manifestVersion": 1, "apiVersion": 1, "id": "com.example.compat",
          "name": "Compat", "version": "1.0.0", "main": "main.js",
          "services": [{ "id": "svc", "name": "Svc", "capabilities": ["translate"] }]
        }
        """
        let v2 = """
        {
          "manifestVersion": 1, "apiVersion": 1, "id": "com.example.compat",
          "name": "Compat", "version": "1.0.1", "minAppVersion": "999.0.0", "main": "main.js",
          "services": [{ "id": "svc", "name": "Svc", "capabilities": ["translate"] }]
        }
        """
        try Data(v1.utf8).write(to: devDir.appendingPathComponent("manifest.json"))
        try Data("async function translate(q){return{text:q.text};}".utf8)
            .write(to: devDir.appendingPathComponent("main.js"))
        let rec = try env.manager.loadDevelopmentFolder(at: devDir)
        try env.manager.setEnabled(true, pluginID: rec.id)
        if case .failure = env.manager.canExecute(pluginID: rec.id, source: .manualQuery) {
            Issue.record("Expected compatible plugin to be executable before reload")
        }
        try Data(v2.utf8).write(to: devDir.appendingPathComponent("manifest.json"))
        _ = try env.manager.reloadPlugin(pluginID: rec.id)
        guard case .failure(.pluginIncompatible) = env.manager.canExecute(pluginID: rec.id, source: .manualQuery) else {
            Issue.record("Expected incompatible plugin to be blocked after reload")
            return
        }

        let audioResult = PluginTranslateResult(
            text: "hello",
            dictionary: PluginDictionaryResult(
                word: "hello",
                phonetics: [PluginWordPhonetic(text: "/həˈloʊ/", audioUrl: "https://example.com/a.mp3")]
            )
        )
        let offline = PluginResultMapper.apply(
            audioResult,
            queryText: "hello",
            from: .english,
            to: .simplifiedChinese,
            networkPolicy: PluginNetworkPolicy(allowsNetwork: false)
        )
        #expect(offline.dictionaryEntry?.phonetics?.first?.speakURL == nil)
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
