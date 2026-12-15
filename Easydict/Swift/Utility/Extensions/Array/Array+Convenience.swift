//
//  Array+Convenience.swift
//  Easydict
//
//  Created by tisfeng on 2023/11/26.
//  Copyright © 2023 izual. All rights reserved.
//

import Foundation

extension [String] {
    func toTraditionalChineseTexts() -> [String] {
        map { $0.toTraditionalChinese() }
    }
}

extension Array {
    /// Convert the array to a pretty-printed JSON string.
    var prettyPrinted: NSString {
        let jsonData = try? JSONSerialization.data(withJSONObject: self, options: .prettyPrinted)
        if let jsonData = jsonData, let jsonString = String(data: jsonData, encoding: .utf8) {
            return jsonString as NSString
        }
        return "[]"
    }
}
