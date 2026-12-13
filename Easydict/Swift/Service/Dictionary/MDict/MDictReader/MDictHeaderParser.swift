//
//  MDictHeaderParser.swift
//  Easydict
//
//  Created by Kuroda Kayn on 2026/05/02.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - Header Parsing

extension MDictReader {
    static func parseHeader(_ data: Data, cursor: inout Int) throws -> MDictHeader {
        guard data.count >= 4 else {
            throw MDictError.invalidFormat("File too small")
        }
        let headerSize = Int(readUInt32BE(data, at: cursor))
        cursor += 4

        guard cursor + headerSize + 4 <= data.count else {
            throw MDictError.invalidFormat("Header size exceeds file")
        }
        let headerBytes = data.subdata(in: cursor ..< cursor + headerSize)
        cursor += headerSize
        cursor += 4

        guard let headerText = String(data: headerBytes, encoding: .utf16LittleEndian) else {
            throw MDictError.encodingError
        }

        let version = Double(extractAttribute("GeneratedByEngineVersion", from: headerText) ?? "2.0") ?? 2.0
        let title = extractAttribute("Title", from: headerText) ?? ""
        let description = extractAttribute("Description", from: headerText) ?? ""
        let formatStr = extractAttribute("Format", from: headerText) ?? "Html"
        let caseSensitive = extractAttribute("KeyCaseSensitive", from: headerText) ?? "No"
        let encodingStr = extractAttribute("Encoding", from: headerText) ?? "utf-8"
        let encryptedStr = extractAttribute("Encrypted", from: headerText) ?? "0"
        let encrypted = parseEncryptedValue(encryptedStr)
        let compactStr = extractAttribute("Compact", from: headerText)
            ?? extractAttribute("Compat", from: headerText)
            ?? "No"
        let isCompact = compactStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "yes"
        let styleSheet = parseStyleSheet(
            extractAttribute("StyleSheet", from: headerText)
        )

        let encoding: String.Encoding
        let normalizedEncoding = encodingStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedEncoding {
        case "utf-16", "utf-16le":
            encoding = .utf16LittleEndian
        case "utf-16be":
            encoding = .utf16BigEndian
        case "gb2312", "gb18030", "gbk":
            encoding = .init(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            ))
        case "big5":
            encoding = .init(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            ))
        case "" where headerText.contains("<Library_Data"):
            encoding = .utf16LittleEndian
        default:
            encoding = .utf8
        }

        return MDictHeader(
            version: version,
            title: title,
            description: description,
            encoding: encoding,
            format: formatStr,
            keyCaseSensitive: caseSensitive.lowercased() == "yes",
            encrypted: encrypted,
            isCompact: isCompact,
            styleSheet: styleSheet
        )
    }

    /// Parses the `StyleSheet` attribute into number-to-tag-pair entries.
    ///
    /// The attribute holds one entry per three lines: the style number, the opening tag,
    /// and the closing tag. Both tags may be empty, which is meaningful: the style
    /// number then expands to nothing. Header attribute values are XML-escaped, so the
    /// tags are unescaped before use. Blank lines are preserved because they represent
    /// empty tags, so the line split must not collapse consecutive newlines.
    static func parseStyleSheet(_ rawValue: String?) -> [String: MDictStyleTagPair] {
        guard let rawValue, !rawValue.isEmpty else { return [:] }

        let normalized = unescapeXMLAttribute(rawValue)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var styleSheet: [String: MDictStyleTagPair] = [:]
        var index = 0
        while index + 2 < lines.count {
            let number = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            let open = lines[index + 1]
            let close = lines[index + 2]
            if !number.isEmpty {
                styleSheet[number] = MDictStyleTagPair(open: open, close: close)
            }
            index += 3
        }
        return styleSheet
    }

    /// Reverses the XML escaping applied to MDict header attribute values.
    static func unescapeXMLAttribute(_ value: String) -> String {
        guard value.contains("&") else { return value }
        // Match the original input once so an escaped ampersand cannot start another reference.
        let reference = try! Regex(#"&(?:lt|gt|quot|apos|amp|#[0-9]+|#x[0-9a-fA-F]+);"#)
        return value.replacing(reference) { match in
            let token = value[match.range]
            switch token {
            case "&lt;": return "<"
            case "&gt;": return ">"
            case "&quot;": return "\""
            case "&apos;": return "'"
            case "&amp;": return "&"
            default:
                let hex = token.hasPrefix("&#x")
                let digits = token.dropFirst(hex ? 3 : 2).dropLast()
                guard let number = UInt32(digits, radix: hex ? 16 : 10),
                      let scalar = Unicode.Scalar(number)
                else { return String(token) }
                return String(scalar)
            }
        }
    }

    static func extractAttribute(_ name: String, from text: String) -> String? {
        let pattern = "\(name)=\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex..., in: text)
              ),
              let range = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return String(text[range])
    }

    static func parseEncryptedValue(_ value: String) -> Int {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let encrypted = Int(normalized) {
            return encrypted
        }
        switch normalized {
        case "", "0", "false", "no", "none":
            return 0
        default:
            return 1
        }
    }

    static func readAttribute(_ name: String, from data: Data) -> String? {
        guard data.count >= 8 else { return nil }
        let headerSize = Int(readUInt32BE(data, at: 0))
        guard headerSize + 4 <= data.count else { return nil }
        let headerBytes = data.subdata(in: 4 ..< 4 + headerSize)
        guard let text = String(data: headerBytes, encoding: .utf16LittleEndian) else { return nil }
        return extractAttribute(name, from: text)
    }
}
