//
//  MDictScript.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/25.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Locate literal resources without executing dictionary code. Keep all other source spans intact.
struct MDictScript {
    // MARK: Internal

    enum Binding {
        case media, style, markup, text
    }

    static func rewrite(_ source: String, transform: (Binding, String) -> String?) -> String {
        var scanner = MDictScript(rest: source[...])
        var result = ""
        var cursor = source.startIndex
        while let token = scanner.next() {
            if let quote = token.first, isQuote(quote) {
                let raw = token.dropFirst().dropLast()
                let delimiter = String(quote)
                let escaped = "\\" + delimiter
                let value = raw.replacingOccurrences(of: escaped, with: delimiter)
                if let replacement = transform(scanner.binding, value), value != replacement {
                    result += source[cursor ..< raw.startIndex]
                    result += replacement.replacingOccurrences(of: delimiter, with: escaped)
                    cursor = raw.endIndex
                }
            }
            scanner.record(token)
        }
        guard cursor != source.startIndex else { return source }
        result += source[cursor...]
        return result
    }

    // MARK: Private

    // Only the current call determines how a comma binds the next argument.
    private enum Scope {
        case statement, expression, write, audio, insertHTML, setAttribute, setProperty
    }

    private static let controls: Set<Substring> = ["if", "while", "for", "with"]
    private static let operators: Set<Substring> = ["++", "--", "+=", "==", "!=", ">=", "<="]

    private var rest: Substring
    private var previous: [Substring] = []
    private var scopes: [Scope] = []
    private var binding: Binding = .text

    private var callScope: Scope {
        if previous.last.map(Self.controls.contains) == true { return .statement }
        if previous.suffix(2) == ["new", "Audio"] { return .audio }
        if previous == ["document", ".", "write"] || previous == ["document", ".", "writeln"] { return .write }
        if previous == ["style", ".", "setProperty"] { return .setProperty }
        switch previous.last {
        case "insertAdjacentHTML": return .insertHTML
        case "setAttribute": return .setAttribute
        default: return .expression
        }
    }

    private var assignment: Binding {
        switch previous.last {
        case "innerHTML", "outerHTML": return .markup
        case "poster", "src": return .media
        case "style": return .style
        default: return previous.starts(with: ["style", "."]) && previous.count == 3 ? .style : .text
        }
    }

    private var nextArgument: Binding {
        switch scopes.last {
        case .insertHTML, .write: return .markup
        case .setProperty: return .style
        case .setAttribute:
            return previous.last?.dropFirst().dropLast() == "style" ? .style : .text
        default: return .text
        }
    }

    /// A slash after an operand is division. At the start of an expression it can open a regexp.
    private var expectsExpression: Bool {
        guard let last = previous.last else { return true }
        switch last {
        case "await", "case", "delete", "do", "else", "in", "instanceof", "of", "return", "throw", "typeof", "void",
             "yield": return true
        case "--", ")", "]", "}", "++": return false
        default: return last.first.map { !Self.isWord($0) && !Self.isQuote($0) } ?? true
        }
    }

    private static func isQuote(_ char: Character) -> Bool {
        char == "'" || char == "\"" || char == "`"
    }

    private static func isWord(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_" || char == "$"
    }

    private mutating func record(_ token: Substring) {
        switch token {
        case "(":
            let scope = callScope
            scopes.append(scope)
            binding = scope == .write ? .markup : scope == .audio ? .media : .text
        case "[", "{":
            let statement = previous.last.map { [";", ")", "else", "try", "finally", "do"].contains($0) } ?? true
            scopes.append(token == "{" && statement ? .statement : .expression)
            binding = .text
        case ")", "]", "}":
            binding = .text
            if scopes.popLast() == .statement {
                // A new statement can start with a regexp, unlike the end of a call or object.
                previous.removeAll(keepingCapacity: true)
                return
            }
        case "=": binding = assignment
        case "+=": binding = assignment == .markup ? .markup : .text
        case ",": binding = nextArgument
        default:
            // Continue only across literal HTML fragments joined with +.
            if binding != .markup || (token != "+" && token.first.map(Self.isQuote) != true) {
                binding = .text
            }
        }
        previous.append(token)
        // The longest recognized callee or assignment target is a three-token property access.
        if previous.count > 3 { previous.removeFirst() }
    }

    private mutating func next() -> Substring? {
        while let char = rest.first {
            if char.isWhitespace {
                rest = rest.drop(while: { $0.isWhitespace })
            } else if rest.hasPrefix("//") {
                rest = rest.drop(while: { !$0.isNewline })
            } else if rest.hasPrefix("/*") {
                guard let end = rest.dropFirst(2).firstRange(of: "*/") else { return nil }
                rest = rest[end.upperBound...]
            } else {
                let start = rest.startIndex
                if Self.isWord(char) {
                    rest = rest.drop(while: Self.isWord)
                } else if Self.isQuote(char) || (char == "/" && expectsExpression) {
                    guard consumeLiteral(char) else { return nil }
                } else {
                    rest.removeFirst(Self.operators.contains(rest.prefix(2)) ? 2 : 1)
                }
                return rest.base[start ..< rest.startIndex]
            }
        }
        return nil
    }

    private mutating func consumeLiteral(_ delimiter: Character) -> Bool {
        rest.removeFirst()
        var inClass = false
        while let char = rest.popFirst() {
            if char == "\\" {
                _ = rest.popFirst()
            } else if char == delimiter, !inClass {
                return true
            } else if delimiter == "/" {
                if char.isNewline { return false }
                if char == "[" { inClass = true }
                if char == "]" { inClass = false }
            }
        }
        return false
    }
}
