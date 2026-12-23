//
//  MDictManager.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/01.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - MDictDictionaryRecord

/// A persisted reference to an imported MDict dictionary.
struct MDictDictionaryRecord: Codable, Defaults.Serializable, Hashable, Identifiable, Sendable {
    let mdxPath: String
    var mddPaths: [String]
    var enabled: Bool
    var title: String
    var resourceAccess: MDictResourceAccess?

    var id: String { mdxPath }

    var mdxURL: URL { URL(fileURLWithPath: mdxPath) }
    var mddURLs: [URL] { mddPaths.map { URL(fileURLWithPath: $0) } }
}

// MARK: - Defaults.Keys

extension Defaults.Keys {
    static let mdictDictionaries = Key<[MDictDictionaryRecord]>(
        "MDictManager_importedDictionaries",
        default: []
    )
}

// MARK: - MDictManager

/// Singleton that manages imported MDict dictionaries and their lifecycle.
///
/// Persists dictionary records via `Defaults` and loads live `MDictDictionary`
/// instances on demand.
@MainActor
final class MDictManager: ObservableObject {
    // MARK: Lifecycle

    private init() {
        self.records = Defaults[.mdictDictionaries]
        normalizePersistedRecords()
    }

    // MARK: Internal

    static let shared = MDictManager()

    @Published private(set) var records: [MDictDictionaryRecord]
    @Published private(set) var loadedDictionaries: [MDictDictionary] = []
    @Published private(set) var loadErrors: [String: Error] = [:]

    var enabledDictionaries: [MDictDictionary] {
        orderedLoadedDictionaries(for: records.filter(\.enabled))
    }

    func dictionariesForLookup() async -> [MDictDictionary] {
        let enabledRecords = records.filter(\.enabled)
        let loadedPaths = Set(loadedDictionaries.map(\.mdxURL.path))
        let missingRecords = enabledRecords.filter { !loadedPaths.contains($0.mdxPath) }
        guard !missingRecords.isEmpty else {
            return orderedLoadedDictionaries(for: enabledRecords)
        }

        let tasks = missingRecords.map { loadingTask(for: $0) }
        await collectLoadedDictionaries(from: tasks)
        return orderedLoadedDictionaries(for: records.filter(\.enabled))
    }

    func setResourceAccess(_ access: MDictResourceAccess?, for record: MDictDictionaryRecord) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        guard access?.applies(to: record.mdxURL) != false else { return }
        records[index].resourceAccess = access
        invalidateDictionary(at: record.mdxPath)
        persist()
    }

    // MARK: - Import

    /// Import an MDX dictionary or an MDD resource file.
    func importDictionary(mdxURL: URL) throws {
        switch mdxURL.pathExtension.lowercased() {
        case "mdx":
            try importMDX(mdxURL)
        case "mdd":
            try importMDD(mdxURL)
        default:
            throw MDictError.invalidFormat("Please import an MDX or MDD file")
        }
    }

    // MARK: - Remove

    func removeDictionary(at offsets: IndexSet) {
        let pathsToRemove = Set(offsets.map { records[$0].mdxPath })
        records.remove(atOffsets: offsets)
        for path in pathsToRemove { invalidateDictionary(at: path) }
        persist()
    }

    func removeDictionary(_ record: MDictDictionaryRecord) {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        removeDictionary(at: IndexSet(integer: index))
    }

    // MARK: - Enable / Disable

    func setEnabled(_ enabled: Bool, for record: MDictDictionaryRecord) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[idx].enabled = enabled
        persist()
    }

    // MARK: - Reorder

    func moveDictionary(from source: IndexSet, to destination: Int) {
        records.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    // MARK: Private

    private struct Load {
        let id = UUID()
        let record: MDictDictionaryRecord
        let task: Task<Result<MDictDictionary, Error>, Never>

        func matches(_ current: MDictDictionaryRecord) -> Bool {
            record.mddPaths == current.mddPaths && record.resourceAccess == current.resourceAccess
        }
    }

    private var loadingTasks: [String: Load] = [:]

    private nonisolated static func loadDictionary(
        from record: MDictDictionaryRecord
    ) async
        -> Result<MDictDictionary, Error> {
        do {
            let dict = try MDictDictionary(
                mdxURL: record.mdxURL,
                mddURLs: record.mddURLs,
                resourceAccess: record.resourceAccess
            )
            return .success(dict)
        } catch {
            logError("MDictManager: failed to load \(record.mdxPath): \(error)")
            return .failure(error)
        }
    }

    private func invalidateLoadingTask(for path: String) {
        if let entry = loadingTasks.removeValue(forKey: path) {
            entry.task.cancel()
        }
    }

    private func importMDX(_ mdxURL: URL) throws {
        let path = mdxURL.path
        let mddURLs = discoverMDDFiles(for: mdxURL)
        if let index = records.firstIndex(where: { $0.mdxPath == path }) {
            if records[index].resourceAccess?.applies(to: mdxURL) == false {
                records[index].resourceAccess = nil
            }
            records[index].mddPaths = mergedMDDPaths(
                records[index].mddPaths,
                with: mddURLs
            )
            invalidateDictionary(at: path)
            persist()
            return
        }

        let dict = try MDictDictionary(mdxURL: mdxURL, mddURLs: mddURLs)
        let record = MDictDictionaryRecord(
            mdxPath: path,
            mddPaths: mddURLs.map(\.path),
            enabled: true,
            title: dict.title
        )
        records.append(record)
        loadedDictionaries.append(dict)
        persist()
    }

    private func loadingTask(for record: MDictDictionaryRecord) -> Load {
        let path = record.mdxPath
        if let existing = loadingTasks[path], existing.matches(record) { return existing }
        invalidateLoadingTask(for: path)
        let load = Load(record: record, task: Task(priority: .userInitiated) {
            await Self.loadDictionary(from: record)
        })
        loadingTasks[path] = load
        return load
    }

    private func collectLoadedDictionaries(from tasks: [Load]) async {
        for load in tasks {
            let path = load.record.mdxPath
            let outcome = await load.task.value
            guard loadingTasks[path]?.id == load.id else { continue }
            loadingTasks[path] = nil
            guard let record = records.first(where: { $0.mdxPath == path }),
                  load.matches(record) else { continue }
            switch outcome {
            case let .success(dictionary):
                mergeLoadedDictionaries([dictionary], errors: [:])
            case let .failure(error):
                mergeLoadedDictionaries([], errors: [path: error])
            }
        }
    }

    private func importMDD(_ mddURL: URL) throws {
        let mdxCandidates = matchingMDXURLs(for: mddURL)
        if let index = records.firstIndex(where: { record in
            mdxCandidates.contains { $0.path == record.mdxPath }
        }) {
            records[index].mddPaths = mergedMDDPaths(
                records[index].mddPaths,
                with: [mddURL]
            )
            invalidateDictionary(at: records[index].mdxPath)
            persist()
            return
        }

        guard let mdxURL = mdxCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw MDictError.invalidFormat("Please import the matching MDX file first")
        }
        try importMDX(mdxURL)
    }

    private func orderedLoadedDictionaries(
        for records: [MDictDictionaryRecord]
    )
        -> [MDictDictionary] {
        var dictionariesByPath: [String: MDictDictionary] = [:]
        for dictionary in loadedDictionaries {
            dictionariesByPath[dictionary.mdxURL.path] = dictionary
        }
        return records.compactMap { dictionariesByPath[$0.mdxPath] }
    }

    private func normalizePersistedRecords() {
        var resourcesByBasePath: [String: Set<String>] = [:]
        var enabledResourceBasePaths = Set<String>()
        for record in records
            where record.enabled && record.mdxURL.pathExtension.lowercased() != "mdx" {
            enabledResourceBasePaths.insert(record.mdxURL.deletingPathExtension().path)
        }
        for record in records where record.mdxURL.pathExtension.lowercased() != "mdx" {
            for basePath in basePathCandidates(for: record.mdxURL) {
                resourcesByBasePath[basePath, default: []].insert(record.mdxPath)
                resourcesByBasePath[basePath, default: []].formUnion(record.mddPaths)
            }
        }

        var normalized: [MDictDictionaryRecord] = []
        var seenPaths = Set<String>()
        for var record in records where record.mdxURL.pathExtension.lowercased() == "mdx" {
            guard seenPaths.insert(record.mdxPath).inserted else { continue }
            let basePath = record.mdxURL.deletingPathExtension().path
            let mddPaths = resourcesByBasePath[basePath, default: []]
                .map { URL(fileURLWithPath: $0) }
            record.mddPaths = mergedMDDPaths(record.mddPaths, with: mddPaths)
            if enabledResourceBasePaths.contains(basePath) {
                record.enabled = true
            }
            normalized.append(record)
        }

        guard normalized != records else { return }
        records = normalized
        Defaults[.mdictDictionaries] = records
    }

    private func mergeLoadedDictionaries(
        _ dictionaries: [MDictDictionary],
        errors: [String: Error]
    ) {
        let replacementPaths = Set(dictionaries.map(\.mdxURL.path)).union(errors.keys)
        loadedDictionaries.removeAll { replacementPaths.contains($0.mdxURL.path) }
        for path in replacementPaths { loadErrors.removeValue(forKey: path) }
        loadedDictionaries.append(contentsOf: dictionaries)
        loadErrors.merge(errors) { _, new in new }
    }

    private func invalidateDictionary(at path: String) {
        invalidateLoadingTask(for: path)
        loadedDictionaries.removeAll { $0.mdxURL.path == path }
        loadErrors[path] = nil
    }

    private func persist() {
        Defaults[.mdictDictionaries] = records
    }

    /// Find MDD files in the same directory as the MDX file with the same base name.
    private func discoverMDDFiles(for mdxURL: URL) -> [URL] {
        let dir = mdxURL.deletingLastPathComponent()
        let baseName = mdxURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else { return [] }

        return contents
            .filter {
                $0.pathExtension.lowercased() == "mdd"
                    && isCompanionMDDName(
                        $0.deletingPathExtension().lastPathComponent,
                        for: baseName
                    )
            }
            .sorted { $0.path < $1.path }
    }

    private func isCompanionMDDName(_ resourceName: String, for baseName: String) -> Bool {
        let escapedBaseName = NSRegularExpression.escapedPattern(for: baseName)
        return resourceName.range(
            of: #"^\#(escapedBaseName)(?:\.\d{1,3})?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private func matchingMDXURLs(for mddURL: URL) -> [URL] {
        basePathCandidates(for: mddURL)
            .map { URL(fileURLWithPath: $0).appendingPathExtension("mdx") }
    }

    private func basePathCandidates(for url: URL) -> [String] {
        let exactURL = url.deletingPathExtension()
        var candidates = [exactURL.path]

        let name = exactURL.lastPathComponent
        if let range = name.range(of: #"\.\d{1,3}$"#, options: .regularExpression) {
            let strippedName = String(name[..<range.lowerBound])
            let strippedURL = exactURL
                .deletingLastPathComponent()
                .appendingPathComponent(strippedName)
            candidates.append(strippedURL.path)
        }

        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private func mergedMDDPaths(_ paths: [String], with urls: [URL]) -> [String] {
        var seen = Set<String>()
        return (paths + urls.map(\.path))
            .filter { URL(fileURLWithPath: $0).pathExtension.lowercased() == "mdd" }
            .filter { seen.insert($0).inserted }
            .sorted()
    }
}
