//
//  BingConfigParser.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - BingConfigParser

enum BingConfigParser {
    static func getIGValue(from htmlString: String) -> String? {
        // IG:"8E24D5A82C3240C8A68683C2484870E6",
        let pattern = #"IG:\s*"([^"]+)""#
        return htmlString.getStringValue(withPattern: pattern)
    }

    static func getParamsAbusePreventionHelperArray(from htmlString: String) -> [String]? {
        // var params_AbusePreventionHelper = [1693880687457,"0T_WDBmVBWjrlS5lBJPS6KYPLOboyyrf",3600000];
        let pattern = #"params_AbusePreventionHelper\s*=\s*\[([^\]]+)\]"#
        guard let arrayString = htmlString.getStringValue(withPattern: pattern) else {
            return nil
        }
        let cleanedString = arrayString.replacingOccurrences(of: "\"", with: "")
        return cleanedString.components(separatedBy: ",")
    }

    static func getDataIidValue(from htmlString: String) -> String? {
        // data-iid="translator.5029"
        let pattern = #"data-iid\s*=\s*"([^"]+)""#
        return htmlString.getStringValue(withPattern: pattern)
    }
}

extension String {
    fileprivate func getStringValue(withPattern pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              match.numberOfRanges >= 2
        else {
            return nil
        }

        if let range = Range(match.range(at: 1), in: self) {
            return String(self[range])
        }
        return nil
    }
}
