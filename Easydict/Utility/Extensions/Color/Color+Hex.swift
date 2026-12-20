//
//  Color+Hex.swift
//  Easydict
//
//  Created by Easydict on 2025/11/25.
//  Copyright © 2025 izual. All rights reserved.
//

import SwiftUI

// MARK: - SwiftUI Color Extension

extension Color {
    /// Initialize Color from hex string.
    ///
    /// Supports various formats:
    /// - `#RGB` (12-bit)
    /// - `#RRGGBB` (24-bit)
    /// - `#AARRGGBB` (32-bit with alpha)
    /// - `RGB`, `RRGGBB`, `AARRGGBB` (without #)
    ///
    /// - Parameters:
    ///   - hex: Hex string (e.g., "#FF5733", "FF5733", "#F57")
    ///   - alpha: Optional alpha override (0.0 to 1.0). If not specified, uses alpha from hex string or defaults to 1.0.
    ///
    /// - Example:
    /// ```swift
    /// let red = Color(hex: "#FF0000")
    /// let blue = Color(hex: "0000FF")
    /// let greenTransparent = Color(hex: "#00FF00", alpha: 0.5)
    /// ```
    init(hex: String, alpha: CGFloat? = nil) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)

        let alphaComp, redComp, greenComp, blueComp: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (alphaComp, redComp, greenComp, blueComp) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (alphaComp, redComp, greenComp, blueComp) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (alphaComp, redComp, greenComp, blueComp) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (alphaComp, redComp, greenComp, blueComp) = (255, 255, 255, 255) // Default to white for invalid format
        }

        self.init(
            .sRGB,
            red: Double(redComp) / 255.0,
            green: Double(greenComp) / 255.0,
            blue: Double(blueComp) / 255.0,
            opacity: alpha ?? Double(alphaComp) / 255.0
        )
    }
}

extension NSColor {
    static func color(withHexString hexString: String, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(Color(hex: hexString, alpha: alpha))
    }
}
