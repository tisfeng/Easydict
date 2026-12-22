//
//  ShortcutConfictAlertMessage.swift
//  Easydict
//
//  Created by tisfeng on 2025/8/25.
//  Copyright © 2025 izual. All rights reserved.
//

import Foundation

struct ShortcutConfictAlertMessage: Identifiable {
    let shortcut: String
    let owner: String

    var id: String { shortcut }
}
