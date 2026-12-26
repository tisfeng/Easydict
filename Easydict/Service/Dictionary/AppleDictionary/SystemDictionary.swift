// SystemDictionary.swift
//
// Copyright (c) 2014 Mattt Thompson
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.

import CoreServices
import Foundation

// MARK: - SystemDictionary

/// A strong reference to one DictionaryServices dictionary. The active list is ordered
/// by the user, whereas lookup by name includes inactive, installed dictionaries.
struct SystemDictionary {
    // MARK: Lifecycle

    init?(named name: String) {
        guard let dictionary = Self.available[name] else { return nil }
        self = dictionary
    }

    private init?(_ reference: DCSDictionary) {
        guard let name = DictionaryServicesAPI.name?(reference)?.takeUnretainedValue() else { return nil }
        self.reference = reference
        self.name = name as String
        self.shortName = DictionaryServicesAPI.shortName?(reference)?.takeUnretainedValue() as String? ?? self.name
        self.identifier = DictionaryServicesAPI.identifier?(reference)?.takeUnretainedValue() as String?
        self.url = DictionaryServicesAPI.url?(reference)?.takeUnretainedValue() as URL?
    }

    // MARK: Internal

    struct Entry {
        let headword: String
        let text: String
        let html: String
    }

    static let active: [SystemDictionary] = {
        guard let list = DictionaryServicesAPI.active?()?.takeUnretainedValue() else { return [] }
        let dictionaries = readDictionaries(list)
        for (index, dictionary) in dictionaries.enumerated() {
            let path = dictionary.url?.lastPathComponent ?? "<missing>"
            logInfo(
                "Active Apple dictionary [\(index)]: \(dictionary.name), \(dictionary.identifier ?? "<missing>"), file=\(path)"
            )
        }
        return dictionaries
    }()

    static let languageNames: [(language: TranslationLanguage, name: String)] = [
        (.simplifiedChinese, "现代汉语规范词典"),
        (.traditionalChinese, "五南國語活用辭典"),
        (.english, "New Oxford American Dictionary"),
        (.japanese, "スーパー大辞林"),
        (.korean, "New Ace Korean Language Dictionary"),
        (.french, "Multidictionnaire de la langue française"),
        (.german, "Duden-Wissensnetz deutsche Sprache"),
        (.italian, "Dizionario italiano da un affiliato di Oxford University Press"),
        (.spanish, "Diccionario General de la Lengua Española Vox"),
        (.portuguese, "Dicionário de Português licenciado para Oxford University Press"),
        (.dutch, "Prisma woordenboek Nederlands"),
    ]

    let name: String
    let shortName: String
    let identifier: String?
    let url: URL?

    func entries(for term: String) -> [Entry] {
        guard !term.isEmpty else { return [] }
        let range = DCSGetTermRangeInString(reference, term as CFString, 0)
        guard range.location != kCFNotFound,
              let match = Range(NSRange(location: range.location, length: range.length), in: term) else { return [] }

        // Exact match, no record limit. The framework owns Get results and transfers Copy results.
        let query = String(term[match]) as CFString
        guard let records = DictionaryServicesAPI.records?(reference, query, 0, 0)?.takeRetainedValue()
        else { return [] }
        return withExtendedLifetime(records) {
            (0 ..< CFArrayGetCount(records)).compactMap { index in
                guard let record = CFArrayGetValueAtIndex(records, index),
                      let headword = DictionaryServicesAPI.headword?(record)?.takeUnretainedValue(),
                      let html = DictionaryServicesAPI.data?(record, 1)?.takeRetainedValue() else { return nil }
                let text = DictionaryServicesAPI.data?(record, 3)?.takeRetainedValue()
                return Entry(headword: headword as String, text: text as String? ?? "", html: html as String)
            }
        }
    }

    // MARK: Private

    private static let available: [String: SystemDictionary] = {
        guard let list = DictionaryServicesAPI.available?()?.takeRetainedValue() else { return [:] }
        // Unlike the ordered active array, the full installed collection is a CFSet.
        let dictionaries = (list as NSSet).allObjects.compactMap { SystemDictionary($0 as! DCSDictionary) }
        return Dictionary(dictionaries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }()

    private let reference: DCSDictionary

    private static func readDictionaries(_ list: CFArray) -> [SystemDictionary] {
        withExtendedLifetime(list) {
            (0 ..< CFArrayGetCount(list)).compactMap { index in
                guard let item = CFArrayGetValueAtIndex(list, index) else { return nil }
                return SystemDictionary(Unmanaged<DCSDictionary>.fromOpaque(item).takeUnretainedValue())
            }
        }
    }
}

// MARK: - DictionaryServicesAPI

/// Only DCSGetTermRangeInString is public. Resolve the remaining DictionaryServices
/// symbols once, so an unavailable SPI disables the corresponding lookup without failing launch.
private enum DictionaryServicesAPI {
    // MARK: Internal

    typealias Available = @convention(c) () -> Unmanaged<CFSet>?
    typealias Dictionaries = @convention(c) () -> Unmanaged<CFArray>?
    typealias Name = @convention(c) (DCSDictionary) -> Unmanaged<CFString>?
    typealias Location = @convention(c) (DCSDictionary) -> Unmanaged<CFURL>?
    typealias Records = @convention(c) (DCSDictionary, CFString, UInt64, Int64) -> Unmanaged<CFArray>?
    typealias Headword = @convention(c) (UnsafeRawPointer) -> Unmanaged<CFString>?
    typealias Data = @convention(c) (UnsafeRawPointer, Int) -> Unmanaged<CFString>?

    static let active: Dictionaries? = resolve("DCSGetActiveDictionaries")
    static let available: Available? = resolve("DCSCopyAvailableDictionaries")
    static let name: Name? = resolve("DCSDictionaryGetName")
    static let shortName: Name? = resolve("DCSDictionaryGetShortName")
    static let identifier: Name? = resolve("DCSDictionaryGetIdentifier")
    static let url: Location? = resolve("DCSDictionaryGetURL")
    static let records: Records? = resolve("DCSCopyRecordsForSearchString")
    static let headword: Headword? = resolve("DCSRecordGetHeadword")
    static let data: Data? = resolve("DCSRecordCopyData")

    // MARK: Private

    private static func resolve<Function>(_ symbol: String) -> Function? {
        // RTLD_DEFAULT searches the framework already linked through CoreServices.
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol) else { return nil }
        return unsafeBitCast(address, to: Function.self)
    }
}
