//
//  Regex+Common.swift
//  Easydict
//
//  Created by tisfeng on 2025/7/6.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

extension Regex where Output == Substring {
    /// Match the full Unicode Han script, including characters outside the basic CJK block.
    static var chineseText: Self {
        /\p{Han}+/
    }

    /// OCR may return either three periods or a single ellipsis.
    static var ellipsis: Self {
        /\.{3}|…/
    }
}
