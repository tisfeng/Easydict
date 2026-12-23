//
//  KeyHolderRowView.swift
//  Easydict
//
//  Created by Sharker on 2024/2/6.
//  Copyright © 2024 izual. All rights reserved.
//

import SwiftUI

struct KeyHolderRowView: View {
    let action: ShortcutAction

    @Binding var confictAlterMessage: ShortcutConfictAlertMessage?

    var body: some View {
        HStack {
            Text(action.title)
            Spacer()
            KeyHolderWrapper(shortcutType: action, confictAlterMessage: $confictAlterMessage)
                .frame(width: 150, height: 28)
                .borderedCard()
        }
    }
}
