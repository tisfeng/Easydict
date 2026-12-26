//
//  String+Convenience.swift
//  Easydict
//
//  Created by tisfeng on 2025/02/17.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import CryptoKit
import Foundation

// MARK: - Swift API

extension String {
    var boolValue: Bool {
        (self as NSString).boolValue
    }

    /// Remove invisible object replacement characters.
    func removeInvisibleChar() -> String {
        replacingOccurrences(of: "\u{fffc}", with: "")
    }

    /// Split by newline only.
    func toParagraphs() -> [String] {
        components(separatedBy: "\n")
    }

    /// Percent-encode using URLQueryAllowed.
    func encode() -> String {
        percentEncoded(excluding: "")
    }

    func decode() -> String {
        removingPercentEncoding ?? self
    }

    /// Only encode if the text is not already encoded.
    func encodeSafely() -> String {
        encodeSafely(excluding: "")
    }

    /// Escape XML reserved characters.
    func escapedXMLString() -> String {
        guard let escaped = CFXMLCreateStringByEscapingEntities(
            nil,
            self as CFString,
            nil
        ) as String? else {
            return self
        }
        return escaped
    }

    func unescapedXMLString() -> String {
        guard let unescaped = CFXMLCreateStringByUnescapingEntities(
            nil,
            self as CFString,
            nil
        ) as String? else {
            return self
        }
        return unescaped
    }

    /// Copy string to pasteboard.
    @discardableResult
    func copyToPasteboard() -> Bool {
        guard !isEmpty else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(self, forType: .string)
    }

    @MainActor
    func copyAndShowToast(_ showToast: Bool) {
        if copyToPasteboard(), showToast {
            AppToast.showCopied()
        }
    }

    /// Check if the string is a valid URL (requires scheme).
    func isURL() -> Bool {
        detectLink() != nil
    }

    /// Detect a URL using NSDataDetector, ensuring the whole string is matched.
    func detectLink() -> URL? {
        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue
        )
        else {
            return nil
        }
        let nsString = self as NSString
        let range = NSRange(location: 0, length: nsString.length)
        guard let result = detector.matches(in: self, options: [], range: range).first,
              result.resultType == .link,
              result.range.length == nsString.length
        else {
            return nil
        }
        return result.url
    }

    func md5() -> String {
        let digest = Insecure.MD5.hash(data: Data(utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func foldedString() -> String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    // MARK: Private

    private func percentEncoded(excluding characters: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        if !characters.isEmpty {
            allowed.remove(charactersIn: characters)
        }
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }

    private func encodeSafely(excluding characters: String) -> String {
        guard let decoded = removingPercentEncoding, decoded == self else {
            return self
        }
        return percentEncoded(excluding: characters)
    }
}

// MARK: - File Timestamps

extension String {
    static func fileTimestampFormatter(includingMilliseconds: Bool = false) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH.mm.ss" + (includingMilliseconds ? ".SSS" : "")
        return formatter
    }
}
