//
//  PluginInstallerTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing
import ZipArchive

// MARK: - PluginInstallerTests

@Suite("Plugin Installer & Transactional Updates")
struct PluginInstallerTests {
    // MARK: Internal

    @Test(
        "Disabling or removing a plugin revokes a running Action before its next write",
        arguments: ["disable", "disableAll", "uninstall"]
    )
    func revokeDelayedAction(operation: String) async throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }
        let manager = env.manager
        let source = try TestPluginEnvironment.examplesRootURL().appendingPathComponent("vocabulary-action")
        let folder = env.root.appendingPathComponent("delayed")
        try FileManager.default.copyItem(at: source, to: folder)
        let script = """
        async function saveToVocabulary() {
            await easydict.storage.set("started", true);
            await new Promise(resolve => setTimeout(resolve, 600));
            await easydict.storage.set("late", true);
        }
        """
        try script.write(to: folder.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)
        let id = try manager.installFolder(from: folder).id
        try manager.setEnabled(true, pluginID: id)
        let action = Task {
            try await PluginActionDispatcher(pluginManager: manager).execute(
                pluginID: id, actionID: "save-word",
                context: PluginActionContext(query: PluginTranslateQuery(text: "hello", from: "en", to: "zh-Hans"))
            )
        }
        defer { action.cancel() }
        for _ in 0 ..< 250 {
            if try manager.storage.getRawJSON(pluginID: id, key: "started") != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try manager.storage.getRawJSON(pluginID: id, key: "started") != nil)
        switch operation {
        case "disable": try manager.setEnabled(false, pluginID: id)
        case "disableAll": try manager.setDisableAllPlugins(true)
        default: try manager.uninstallPlugin(pluginID: id, purgeData: true)
        }
        await #expect(throws: CancellationError.self) { try await action.value }
        try await Task.sleep(for: .milliseconds(700))
        #expect(try manager.storage.getRawJSON(pluginID: id, key: "late") == nil)
    }

    @Test("Installs valid .edictplugin ZIP archive and preserves existing version on failed same-ID update")
    func testArchiveInstallAndTransactionalFailedUpdate() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let v1Archive = try env.makeArchive(
            pluginID: "com.example.transactional",
            version: "1.0.0",
            script: "async function translate(q) { return { text: 'v1:' + q.text }; }"
        )
        let recordV1 = try env.manager.installArchive(at: v1Archive)
        #expect(recordV1.id == "com.example.transactional")
        #expect(recordV1.manifest.version == "1.0.0")
        #expect(recordV1.enabled == false)

        // Enable v1 so we can verify update preserves enabled state and failed update preserves v1 code.
        try env.manager.setEnabled(true, pluginID: recordV1.id)

        // Attempt update with a broken manifest (missing entry script).
        let brokenArchive = try env.makeRawZip(entries: [
            ("manifest.json", Data(Self.manifestJSON(id: "com.example.transactional", version: "2.0.0").utf8)),
        ])
        #expect(throws: PluginInstallError.self) {
            try env.manager.installArchive(at: brokenArchive)
        }

        // Verify v1.0.0 is still intact on disk and in registry.
        let preserved = try #require(env.manager.plugin(id: "com.example.transactional"))
        #expect(preserved.manifest.version == "1.0.0")
        #expect(preserved.enabled == true)
        let preservedScript = try env.manager.script(for: "com.example.transactional")
        #expect(preservedScript.contains("v1:"))

        // Now perform a valid manual update to v2.0.0 and verify user flags are preserved.
        let v2Archive = try env.makeArchive(
            pluginID: "com.example.transactional",
            version: "2.0.0",
            script: "async function translate(q) { return { text: 'v2:' + q.text }; }"
        )
        let recordV2 = try env.manager.installArchive(at: v2Archive)
        #expect(recordV2.manifest.version == "2.0.0")
        #expect(recordV2.enabled == true)
        #expect(try env.manager.script(for: "com.example.transactional").contains("v2:"))
    }

    @Test("Rejects path traversal and symlink entries in ZIP archives before extraction")
    func testRejectsPathTraversalAndSymlinkArchives() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        // Craft a minimal valid ZIP containing a `../escape.js` Central Directory entry.
        let traversalZip = try env.writeMinimalZip(
            entryName: "../escape.js",
            payload: Data("alert(1)".utf8),
            isSymlink: false
        )
        #expect(throws: PluginInstallError.unsafeArchiveEntry("../escape.js")) {
            try env.installer.installArchive(at: traversalZip)
        }

        // Craft a minimal valid ZIP containing a UNIX symlink entry.
        let symlinkZip = try env.writeMinimalZip(
            entryName: "main.js",
            payload: Data("/etc/passwd".utf8),
            isSymlink: true
        )
        #expect(throws: PluginInstallError.symlinkNotAllowed("main.js")) {
            try env.installer.installArchive(at: symlinkZip)
        }
    }

    @Test("Loads local development folder, rejects symlinks inside folder, and uninstall does not delete dev folder")
    func testDevelopmentFolderLoadReloadAndUninstall() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let devDir = env.root.appendingPathComponent("dev-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try Self.manifestJSON(id: "com.example.devfolder", version: "1.0.0")
            .write(to: devDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "async function translate(q) { return { text: 'dev1' }; }"
            .write(to: devDir.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)

        let loaded = try env.manager.loadDevelopmentFolder(at: devDir)
        #expect(loaded.isDevelopmentFolder)
        #expect(try env.manager.script(for: loaded.id).contains("dev1"))

        // Update dev folder on disk and reload.
        try Self.manifestJSON(id: "com.example.devfolder", version: "1.1.0")
            .write(to: devDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let reloaded = try env.manager.reloadPlugin(pluginID: loaded.id)
        #expect(reloaded.manifest.version == "1.1.0")

        // Adding a symlink inside dev folder causes reload to fail safely.
        let symlinkURL = devDir.appendingPathComponent("evil-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "/etc/hosts")
        #expect(throws: PluginInstallError.symlinkNotAllowed("evil-link")) {
            try env.manager.reloadPlugin(pluginID: loaded.id)
        }
        try FileManager.default.removeItem(at: symlinkURL)

        // Uninstall must NOT delete the user's external development folder.
        try env.manager.uninstallPlugin(pluginID: loaded.id, purgeData: true)
        #expect(env.manager.plugin(id: loaded.id) == nil)
        #expect(FileManager.default.fileExists(atPath: devDir.path))
    }

    @Test("Uninstall removes installed archive package and purgeData removes PluginData, secrets, and logs")
    func testUninstallWithPurgeData() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let manifestWithSecret = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.purgeable",
          "name": "Purgeable",
          "version": "1.0.0",
          "main": "main.js",
          "services": [{ "id": "purgeable", "name": "Purgeable", "capabilities": ["translate"] }],
          "options": [
            { "key": "apiKey", "type": "secret", "title": "API Key" },
            { "key": "mode", "type": "text", "title": "Mode", "default": "fast" }
          ]
        }
        """
        let archive = try env.makeRawZip(entries: [
            ("manifest.json", Data(manifestWithSecret.utf8)),
            ("main.js", Data("async function translate(q) { return { text: q.text }; }".utf8)),
        ])

        let record = try env.manager.installArchive(at: archive)
        try env.manager.setOption(.string("accurate"), key: "mode", pluginID: record.id)
        try env.manager.setSecret("top-secret-value", key: "apiKey", pluginID: record.id)
        env.manager.writeRedactedLog(level: "info", pluginID: record.id, message: "hello top-secret-value")

        #expect(FileManager.default.fileExists(atPath: env.pathManager.pluginDirectory(for: record.id).path))
        #expect(FileManager.default.fileExists(atPath: env.pathManager.pluginOptionsFileURL(for: record.id).path))
        #expect(FileManager.default.fileExists(atPath: env.pathManager.pluginLogFileURL(for: record.id).path))
        #expect(env.manager.hasSecret(key: "apiKey", pluginID: record.id))

        try env.manager.uninstallPlugin(pluginID: record.id, purgeData: true)

        #expect(!FileManager.default.fileExists(atPath: env.pathManager.pluginDirectory(for: record.id).path))
        #expect(!FileManager.default.fileExists(atPath: env.pathManager.pluginDataDirectory(for: record.id).path))
        #expect(!FileManager.default.fileExists(atPath: env.pathManager.pluginLogFileURL(for: record.id).path))
        #expect(!env.manager.hasSecret(key: "apiKey", pluginID: record.id))
    }

    @Test("Install and upgrade roll back package and in-memory snapshot when registry persistence fails")
    func testTransactionalRollbackOnRegistrySaveFailure() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let v1Archive = try env.makeArchive(
            pluginID: "com.example.rollback",
            version: "1.0.0",
            script: "async function translate(q) { return { text: 'v1:' + q.text }; }"
        )
        let v2Archive = try env.makeArchive(
            pluginID: "com.example.rollback",
            version: "2.0.0",
            script: "async function translate(q) { return { text: 'v2:' + q.text }; }"
        )

        let v1Record = try env.manager.installArchive(at: v1Archive)
        #expect(v1Record.manifest.version == "1.0.0")

        // Force registry.save to fail by replacing installed.json with a directory at the same path.
        let registryFile = env.pathManager.pluginRegistryFileURL
        let originalRegistryData = try Data(contentsOf: registryFile)
        try FileManager.default.removeItem(at: registryFile)
        try FileManager.default.createDirectory(at: registryFile, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: registryFile)
            try? originalRegistryData.write(to: registryFile)
        }

        #expect(throws: Error.self) {
            try env.manager.installArchive(at: v2Archive)
        }

        // Prior v1 package on disk AND in-memory snapshot must remain intact.
        #expect(env.manager.plugin(id: "com.example.rollback")?.manifest.version == "1.0.0")
        let scriptOnDisk = try env.manager.script(for: "com.example.rollback")
        #expect(scriptOnDisk.contains("v1:"))
    }

    @Test("Reload blocks unauthorized permissions.services escalation and persists approvedBuiltInServices")
    func testBuiltInServicesPermissionEscalationBlockedOnReload() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let devDir = env.root.appendingPathComponent("dev-services", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try Data(Self.manifestJSON(id: "com.example.svcperm", version: "1.0.0").utf8)
            .write(to: devDir.appendingPathComponent("manifest.json"))
        try Data("async function translate(q) { return { text: q.text }; }".utf8)
            .write(to: devDir.appendingPathComponent("main.js"))

        let record = try env.manager.loadDevelopmentFolder(at: devDir)
        #expect(!record.approvedBuiltInServices)

        // Mutate manifest on disk to add permissions.services without user approval.
        let escalatedManifest = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.svcperm",
          "name": "Test Plugin",
          "version": "1.0.1",
          "main": "main.js",
          "permissions": {
            "services": ["google"]
          },
          "services": [{ "id": "test-service", "name": "Test Service", "capabilities": ["translate"] }]
        }
        """
        try Data(escalatedManifest.utf8).write(to: devDir.appendingPathComponent("manifest.json"))

        #expect(throws: PluginManagerError.self) {
            try env.manager.reloadPlugin(pluginID: "com.example.svcperm")
        }

        // Explicit approval persists across reload.
        let approved = try env.manager.loadDevelopmentFolder(at: devDir, approvedBuiltInServices: true)
        #expect(approved.approvedBuiltInServices)
        let reloaded = try env.manager.reloadPlugin(pluginID: "com.example.svcperm")
        #expect(reloaded.approvedBuiltInServices)

        let unrestricted = escalatedManifest.replacingOccurrences(of: #"["google"]"#, with: "true")
        try Data(unrestricted.utf8).write(to: devDir.appendingPathComponent("manifest.json"))
        #expect(throws: PluginManagerError.self) {
            try env.manager.reloadPlugin(pluginID: record.id)
        }
        let updated = try env.manager.loadDevelopmentFolder(at: devDir, approvedBuiltInServices: true)
        #expect(env.manager.effectivePermissions(for: updated).allowsService("DeepL"))
    }

    @Test("Uninstall with purge deletes historical Keychain secret keys removed in upgrades")
    func testPurgeDeletesHistoricalSecretKeys() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let v1Manifest = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.histsecret",
          "name": "Hist Secret",
          "version": "1.0.0",
          "main": "main.js",
          "services": [{ "id": "svc", "name": "Svc", "capabilities": ["translate"] }],
          "options": [{ "key": "oldApiKey", "type": "secret", "title": "Old Key" }]
        }
        """
        let v2Manifest = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "com.example.histsecret",
          "name": "Hist Secret",
          "version": "2.0.0",
          "main": "main.js",
          "services": [{ "id": "svc", "name": "Svc", "capabilities": ["translate"] }],
          "options": [{ "key": "newApiKey", "type": "secret", "title": "New Key" }]
        }
        """
        let script = Data("async function translate(q) { return { text: q.text }; }".utf8)
        let v1Zip = try env.makeRawZip(entries: [("manifest.json", Data(v1Manifest.utf8)), ("main.js", script)])
        let v2Zip = try env.makeRawZip(entries: [("manifest.json", Data(v2Manifest.utf8)), ("main.js", script)])

        _ = try env.manager.installArchive(at: v1Zip)
        try env.manager.setSecret("old-secret-val", key: "oldApiKey", pluginID: "com.example.histsecret")
        #expect(env.manager.hasSecret(key: "oldApiKey", pluginID: "com.example.histsecret"))

        let upgraded = try env.manager.installArchive(at: v2Zip)
        #expect(upgraded.knownSecretKeys.contains("oldApiKey"))
        #expect(upgraded.knownSecretKeys.contains("newApiKey"))
        try env.manager.setSecret("new-secret-val", key: "newApiKey", pluginID: "com.example.histsecret")

        try env.manager.uninstallPlugin(pluginID: "com.example.histsecret", purgeData: true)
        #expect(!env.manager.hasSecret(key: "oldApiKey", pluginID: "com.example.histsecret"))
        #expect(!env.manager.hasSecret(key: "newApiKey", pluginID: "com.example.histsecret"))

        // Retain-data uninstall -> reinstall v2 without oldApiKey -> purgeData still deletes oldApiKey.
        _ = try env.manager.installArchive(at: v1Zip)
        try env.manager.setSecret("retained-old-secret", key: "oldApiKey", pluginID: "com.example.histsecret")
        try env.manager.uninstallPlugin(pluginID: "com.example.histsecret", purgeData: false)
        _ = try env.manager.installArchive(at: v2Zip)
        try env.manager.uninstallPlugin(pluginID: "com.example.histsecret", purgeData: true)
        #expect(!env.manager.hasSecret(key: "oldApiKey", pluginID: "com.example.histsecret"))
    }

    @Test("Dev-folder runtime script/icon reads reject symlink escapes")
    func testSymlinkEscapesRejectedInDevFolder() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let outsideFile = env.root.appendingPathComponent("outside.txt")
        try Data("sensitive".utf8).write(to: outsideFile)

        // 1. Dev folder post-load symlink swap for main.js is rejected at runtime.
        let devDir = env.root.appendingPathComponent("dev-symlink", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try Data(Self.manifestJSON(id: "com.example.devsym", version: "1.0.0").utf8)
            .write(to: devDir.appendingPathComponent("manifest.json"))
        let mainURL = devDir.appendingPathComponent("main.js")
        try Data("async function translate(q) { return { text: q.text }; }".utf8).write(to: mainURL)

        _ = try env.manager.loadDevelopmentFolder(at: devDir)
        try FileManager.default.removeItem(at: mainURL)
        try FileManager.default.createSymbolicLink(at: mainURL, withDestinationURL: outsideFile)

        #expect(throws: PluginManagerError.self) {
            _ = try env.manager.script(for: "com.example.devsym")
        }

        // 3. Dev folder root directory itself replaced with a symlink to an external directory is rejected at runtime.
        let externalDir = env.root.appendingPathComponent("external-root", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try Data("async function translate(q) { return { text: 'hijacked' }; }".utf8)
            .write(to: externalDir.appendingPathComponent("main.js"))

        try FileManager.default.removeItem(at: devDir)
        try FileManager.default.createSymbolicLink(at: devDir, withDestinationURL: externalDir)

        #expect(throws: PluginManagerError.self) {
            _ = try env.manager.script(for: "com.example.devsym")
        }
    }

    @Test("installFolder copies plain folder into Plugins/<id>/ and survives deleting the original folder")
    func testInstallFolderCopiesIntoInternalPluginsDirectoryAndSurvivesSourceDeletion() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let externalFolder = env.root.appendingPathComponent("external-plugin-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: externalFolder, withIntermediateDirectories: true)
        try Self.manifestJSON(id: "com.example.copiedfolder", version: "1.0.0")
            .write(to: externalFolder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "async function translate(q) { return { text: 'copied:' + q.text }; }"
            .write(to: externalFolder.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)

        let record = try env.manager.installFolder(from: externalFolder)
        #expect(record.id == "com.example.copiedfolder")
        #expect(!record.isDevelopmentFolder)
        #expect(record.sourceKind == .archive)
        #expect(!record.enabled)

        let internalPluginDir = env.pathManager.pluginDirectory(for: record.id)
        #expect(FileManager.default.fileExists(atPath: internalPluginDir.appendingPathComponent("manifest.json").path))
        #expect(FileManager.default.fileExists(atPath: internalPluginDir.appendingPathComponent("main.js").path))

        // Delete the original external folder completely.
        try FileManager.default.removeItem(at: externalFolder)
        #expect(!FileManager.default.fileExists(atPath: externalFolder.path))

        // The installed plugin must continue to load and reload cleanly from internal Plugins/<id>/.
        let loadedScript = try env.manager.script(for: record.id)
        #expect(loadedScript.contains("copied:"))

        try env.manager.setEnabled(true, pluginID: record.id)
        let authResult = env.manager.canExecute(pluginID: record.id, source: .manualQuery)
        #expect((try? authResult.get().id) == record.id)

        let reloaded = try env.manager.reloadPlugin(pluginID: record.id)
        #expect(reloaded.manifest.version == "1.0.0")
    }

    @Test("installFolder rejects symlinks inside plain folders before copying")
    func testInstallFolderRejectsSymlinks() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let externalFolder = env.root.appendingPathComponent("symlink-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: externalFolder, withIntermediateDirectories: true)
        try Self.manifestJSON(id: "com.example.symfolder", version: "1.0.0")
            .write(to: externalFolder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "async function translate(q) { return { text: q.text }; }"
            .write(to: externalFolder.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: externalFolder.appendingPathComponent("escape").path,
            withDestinationPath: "/etc/hosts"
        )

        #expect(throws: PluginInstallError.symlinkNotAllowed("escape")) {
            try env.manager.installFolder(from: externalFolder)
        }
        #expect(!FileManager.default
            .fileExists(atPath: env.pathManager.pluginDirectory(for: "com.example.symfolder").path))
    }

    @MainActor
    @Test("PluginManager and ServiceStore keep plugin enabled state in sync across query windows")
    func testServiceStoreAndPluginEnabledSync() throws {
        let env = try TestPluginEnvironment()
        defer { env.cleanup() }

        let suiteName = "com.izual.Easydict.tests.sync.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let serviceStore = ServiceStore(userDefaults: defaults, serviceFactory: env.serviceFactory)
        let archive = try env.makeArchive(
            pluginID: "com.example.syncplugin",
            version: "1.0.0",
            script: "async function translate(q) { return { text: q.text }; }"
        )
        let record = try env.manager.installArchive(at: archive)
        let typeID = record.serviceType.rawValue

        #expect(serviceStore.addServiceType(typeID, windowType: .mini))
        #expect(serviceStore.addServiceType(typeID, windowType: .main))
        #expect(!serviceStore.isServiceEnabledInAnyWindow(record.serviceType))
        #expect(env.manager.plugin(id: record.id)?.enabled == false)

        // Enabling in mini window enables the plugin.
        serviceStore.setServiceEnabled(true, serviceTypeId: typeID, windowType: .mini)
        try env.manager.syncEnabledState(
            forServiceType: record.serviceType,
            enabledInWindow: true,
            serviceStore: serviceStore
        )
        #expect(env.manager.plugin(id: record.id)?.enabled == true)

        // Enabling in main too, then disabling mini alone keeps plugin enabled because main is still enabled.
        serviceStore.setServiceEnabled(true, serviceTypeId: typeID, windowType: .main)
        serviceStore.setServiceEnabled(false, serviceTypeId: typeID, windowType: .mini)
        try env.manager.syncEnabledState(
            forServiceType: record.serviceType,
            enabledInWindow: false,
            serviceStore: serviceStore
        )
        #expect(env.manager.plugin(id: record.id)?.enabled == true)

        // Disabling the last enabled window disables the plugin.
        serviceStore.setServiceEnabled(false, serviceTypeId: typeID, windowType: .main)
        try env.manager.syncEnabledState(
            forServiceType: record.serviceType,
            enabledInWindow: false,
            serviceStore: serviceStore
        )
        #expect(env.manager.plugin(id: record.id)?.enabled == false)

        // Enabling via setEnabledSyncingServiceStore mirrors to all windows containing the plugin.
        try env.manager.setEnabledSyncingServiceStore(true, pluginID: record.id, serviceStore: serviceStore)
        #expect(env.manager.plugin(id: record.id)?.enabled == true)
        #expect(serviceStore.enabledServiceTypeIDs(.mini).contains(typeID))
        #expect(serviceStore.enabledServiceTypeIDs(.main).contains(typeID))

        try env.manager.setEnabledSyncingServiceStore(false, pluginID: record.id, serviceStore: serviceStore)
        #expect(env.manager.plugin(id: record.id)?.enabled == false)
        #expect(!serviceStore.isServiceEnabledInAnyWindow(record.serviceType))
    }

    // MARK: Private

    private static func manifestJSON(id: String, version: String) -> String {
        """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "\(id)",
          "name": "Test Plugin",
          "version": "\(version)",
          "main": "main.js",
          "services": [
            {
              "id": "test-service",
              "name": "Test Service",
              "capabilities": ["translate"]
            }
          ]
        }
        """
    }
}

// MARK: - TestPluginEnvironment

final class TestPluginEnvironment {
    // MARK: Lifecycle

    init(
        runtime: PluginRuntimeManaging? = nil,
        serviceFactory: QueryServiceFactory = QueryServiceFactory()
    ) throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-plugin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        self.pathManager = AppPathManager(
            bundleIdentifier: "com.izual.Easydict.tests",
            applicationSupportBaseURL: root.appendingPathComponent("AppSupport", isDirectory: true),
            cachesBaseURL: root.appendingPathComponent("Caches", isDirectory: true)
        )
        self.secretStore = InMemoryPluginSecretStore()
        self.serviceFactory = serviceFactory
        self.installer = PluginInstaller(pathManager: pathManager)
        self.manager = PluginManager(
            pathManager: pathManager,
            secretStore: secretStore,
            runtime: runtime,
            serviceFactory: serviceFactory,
            notificationCenter: NotificationCenter()
        )
    }

    // MARK: Internal

    let root: URL
    let pathManager: AppPathManager
    let secretStore: InMemoryPluginSecretStore
    let serviceFactory: QueryServiceFactory
    let installer: PluginInstaller
    let manager: PluginManager

    static func examplesRootURL(filePath: String = #filePath) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("easydict-plugin-test-fixtures-v3", isDirectory: true)
        if fm.fileExists(atPath: root.appendingPathComponent("vocabulary-action/main.js").path) {
            return root
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try writeUppercaseFixture(under: root)
        try writeDictionaryFixture(under: root)
        try writeCustomTranslatorFixture(under: root)
        try writeVocabularyActionFixture(under: root)
        return root
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func makeArchive(pluginID: String, version: String, script: String) throws -> URL {
        let manifest = """
        {
          "manifestVersion": 1,
          "apiVersion": 1,
          "id": "\(pluginID)",
          "name": "Plugin \(pluginID)",
          "version": "\(version)",
          "main": "main.js",
          "services": [
            {
              "id": "primary",
              "name": "Primary \(version)",
              "capabilities": ["translate"]
            }
          ]
        }
        """
        return try makeRawZip(entries: [
            ("manifest.json", Data(manifest.utf8)),
            ("main.js", Data(script.utf8)),
        ])
    }

    func makeRawZip(entries: [(String, Data)]) throws -> URL {
        let staging = root.appendingPathComponent("zip-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for (relPath, data) in entries {
            let fileURL = staging.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL)
        }
        let zipURL = root.appendingPathComponent("\(UUID().uuidString).edictplugin")
        let created = SSZipArchive.createZipFile(atPath: zipURL.path, withContentsOfDirectory: staging.path)
        guard created else {
            throw PluginInstallError.invalidArchive("Failed to create test zip archive.")
        }
        return zipURL
    }

    /// Writes a minimal uncompressed (STORE) ZIP file with full control over entry name and UNIX mode
    /// so security tests can verify traversal and symlink rejection deterministically.
    func writeMinimalZip(entryName: String, payload: Data, isSymlink: Bool) throws -> URL {
        let nameData = Data(entryName.utf8)
        var data = Data()

        func appendUInt16LE(_ value: UInt16) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }
        func appendUInt32LE(_ value: UInt32) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        }

        // Local file header
        let localHeaderOffset = UInt32(data.count)
        appendUInt32LE(0x0403_4B50)
        appendUInt16LE(20) // version needed
        appendUInt16LE(0) // flags
        appendUInt16LE(0) // compression: STORE
        appendUInt16LE(0) // mod time
        appendUInt16LE(0) // mod date
        appendUInt32LE(0) // crc32 (unchecked by central directory inspector)
        appendUInt32LE(UInt32(payload.count))
        appendUInt32LE(UInt32(payload.count))
        appendUInt16LE(UInt16(nameData.count))
        appendUInt16LE(0) // extra length
        data.append(nameData)
        data.append(payload)

        // Central directory header
        let cdOffset = UInt32(data.count)
        appendUInt32LE(0x0201_4B50)
        appendUInt16LE((3 << 8) | 20) // version made by: UNIX (3)
        appendUInt16LE(20) // version needed
        appendUInt16LE(0) // flags
        appendUInt16LE(0) // compression: STORE
        appendUInt16LE(0) // mod time
        appendUInt16LE(0) // mod date
        appendUInt32LE(0) // crc32
        appendUInt32LE(UInt32(payload.count))
        appendUInt32LE(UInt32(payload.count))
        appendUInt16LE(UInt16(nameData.count))
        appendUInt16LE(0) // extra length
        appendUInt16LE(0) // comment length
        appendUInt16LE(0) // disk number
        appendUInt16LE(0) // internal attrs
        let unixMode: UInt32 = isSymlink ? (0o120777 << 16) : (0o100644 << 16)
        appendUInt32LE(unixMode)
        appendUInt32LE(localHeaderOffset)
        data.append(nameData)

        let cdSize = UInt32(data.count) - cdOffset

        // End of central directory
        appendUInt32LE(0x0605_4B50)
        appendUInt16LE(0) // disk
        appendUInt16LE(0) // start disk
        appendUInt16LE(1) // entries on disk
        appendUInt16LE(1) // total entries
        appendUInt32LE(cdSize)
        appendUInt32LE(cdOffset)
        appendUInt16LE(0) // comment length

        let url = root.appendingPathComponent("\(UUID().uuidString).edictplugin")
        try data.write(to: url)
        return url
    }

    // MARK: Private

    private static func writeFixture(
        _ name: String,
        under root: URL,
        manifest: String,
        mainJS: String
    ) throws {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        try Data(mainJS.utf8).write(to: dir.appendingPathComponent("main.js"))
    }

    private static func writeUppercaseFixture(under root: URL) throws {
        try writeFixture(
            "uppercase",
            under: root,
            manifest: """
            {
              "manifestVersion": 1, "apiVersion": 1,
              "id": "app.easydict.example.uppercase", "name": "Uppercase Example",
              "version": "1.0.0", "author": "Easydict", "main": "main.js",
              "services": [{ "id": "uppercase", "name": "Uppercase", "capabilities": ["translate"] }]
            }
            """,
            mainJS: "async function translate(query) { return { text: query.text.trim().toUpperCase() }; }"
        )
    }

    private static func writeDictionaryFixture(under root: URL) throws {
        try writeFixture(
            "dictionary",
            under: root,
            manifest: """
            {
              "manifestVersion": 1, "apiVersion": 1,
              "id": "app.easydict.example.dictionary", "name": "Structured Dictionary Example",
              "version": "1.0.0", "author": "Easydict", "main": "main.js",
              "services": [{
                "id": "example-dictionary", "name": "Example Dictionary",
                "capabilities": ["dictionary"], "supportedLanguages": ["en"]
              }],
              "permissions": {
                "network": true
              },
              "options": [{
                "key": "maxExamples", "type": "number", "title": "Max Examples",
                "default": 2, "min": 0, "max": 5, "step": 1
              }]
            }
            """,
            mainJS: """
            async function translate(query) {
              const word = query.text.trim();
              const maxExamples = easydict.options.getNumber("maxExamples") ?? 2;
              const url = "https://api.dictionaryapi.dev/api/v2/entries/en/" + encodeURIComponent(word);
              const res = await fetch(url, { method: "GET", signal: query.signal });
              if (!res.ok) throw new Error("Dictionary lookup failed (" + res.status + ")");
              const entry = (await res.json())[0];
              const phonetics = (entry.phonetics || [])
                .map(p => ({
                  text: typeof p.text === "string" ? p.text.trim().replace(/^\\/+|\\/+$/g, "") : "",
                  audioUrl: p.audio && p.audio.startsWith("https://") ? p.audio : undefined
                }))
                .filter(p => p.text.length > 0);
              const definitions = (entry.meanings || []).map(m => {
                const defs = m.definitions || [];
                const examples = defs.map(d => d.example).filter(Boolean).slice(0, maxExamples);
                return {
                  partOfSpeech: m.partOfSpeech,
                  meanings: defs.map(d => d.definition).filter(Boolean),
                  examples: examples.length > 0 ? examples : undefined
                };
              });
              const text = (definitions[0] && definitions[0].meanings[0]) || word;
              return {
                text, detectedLanguage: "en",
                dictionary: { word: entry.word || word, phonetics, definitions }
              };
            }
            """
        )
    }

    private static func writeCustomTranslatorFixture(under root: URL) throws {
        try writeFixture(
            "custom-translator",
            under: root,
            manifest: """
            {
              "manifestVersion": 1, "apiVersion": 1,
              "id": "app.easydict.example.custom-translator", "name": "Custom Translator Example",
              "version": "1.0.0", "author": "Easydict", "main": "main.js",
              "services": [{ "id": "custom-translator", "name": "Custom Translator", "capabilities": ["translate"] }],
              "permissions": {
                "network": true
              },
              "options": [
                { "key": "apiKey", "type": "secret", "title": "API Key", "required": true },
                {
                  "key": "tone", "type": "select", "title": "Tone", "default": "neutral",
                  "options": [
                    { "value": "neutral", "label": "Neutral" },
                    { "value": "formal", "label": "Formal" }
                  ]
                },
                { "key": "preserveFormatting", "type": "boolean", "title": "Preserve Formatting", "default": true }
              ]
            }
            """,
            mainJS: """
            async function translate(query) {
              const tone = easydict.options.getString("tone") || "neutral";
              const preserveFormatting = easydict.options.getBoolean("preserveFormatting") !== false;
              const res = await fetch("https://api.example.com/v1/translate", {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                auth: { type: "bearer", secret: "apiKey" },
                body: JSON.stringify({
                  text: query.text, sourceLanguage: query.from, targetLanguage: query.to,
                  tone, preserveFormatting
                }),
                signal: query.signal
              });
              if (!res.ok) throw new Error("Translation failed (" + res.status + ")");
              const data = await res.json();
              return { text: data.translatedText, detectedLanguage: data.detectedLanguage };
            }
            """
        )
    }

    private static func writeVocabularyActionFixture(under root: URL) throws {
        try writeFixture(
            "vocabulary-action",
            under: root,
            manifest: """
            {
              "manifestVersion": 1, "apiVersion": 1,
              "id": "app.easydict.example.vocabulary-action", "name": "Vocabulary Action Example",
              "version": "1.0.0", "author": "Easydict", "main": "main.js",
              "actions": [{
                "id": "save-word", "title": "Save to Wordbook", "handler": "saveToVocabulary",
                "contexts": ["query-result"], "when": { "hasResult": true, "queryType": "word" }
              }],
              "permissions": { "storage": true, "ui": true },
              "options": [{
                "key": "maxEntries", "type": "number", "title": "Max Saved Words",
                "default": 200, "min": 10, "max": 2000, "step": 10
              }]
            }
            """,
            mainJS: """
            async function saveToVocabulary(context) {
              const word = context.text.trim();
              const maxEntries = easydict.options.getNumber("maxEntries") ?? 200;
              const existing = (await easydict.storage.get("wordbook")) || [];
              const translation = context.result && context.result.text ? context.result.text.trim() : "";
              const filtered = existing.filter(item => item.word.toLowerCase() !== word.toLowerCase());
              filtered.unshift({
                word, translation, from: context.from, to: context.to, savedAt: new Date().toISOString()
              });
              const updated = filtered.slice(0, maxEntries);
              await easydict.storage.set("wordbook", updated);
              await easydict.ui.showToast('Saved "' + word + '" (' + updated.length + ' words)', "success");
            }
            """
        )
    }
}
