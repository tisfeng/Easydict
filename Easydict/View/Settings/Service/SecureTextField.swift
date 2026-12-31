//
//  SecureTextField.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/28.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import SFSafeSymbols
import SwiftUI

// MARK: - SecureTextField

struct SecureTextField: View {
    // MARK: Lifecycle

    init(title: LocalizedStringKey, placeholder: String, text: Binding<String>, isSecret: Bool = true) {
        self.title = title
        self.placeholder = placeholder
        self._text = text
        self.isSecret = isSecret
        self._showText = State(initialValue: !isSecret)
    }

    // MARK: Internal

    @Binding var text: String

    let title: LocalizedStringKey
    let placeholder: String

    var body: some View {
        HStack {
            ZStack {
                SecureField(title, text: $text)
                    .lineLimit(lineLimit)
                    .focused($focus, equals: .secure)
                    .opacity(showText ? 0 : 1)
                    .allowsHitTesting(!showText)
                    .accessibilityHidden(showText)
                TextField(title, text: $text, prompt: Text(verbatim: placeholder))
                    .lineLimit(lineLimit)
                    .focused($focus, equals: .text)
                    .opacity(showText || (text.isEmpty) ? 1 : 0)
                    .allowsHitTesting(showText)
                    .accessibilityHidden(!showText)
            }

            SettingsIconButton(
                showText ? "setting.service.hide_password" : "setting.service.show_password",
                systemSymbol: showText ? .eyeSlashFill : .eyeFill
            ) {
                showText.toggle()
            }
        }
        .onChange(of: focus) { _, newValue in
            // if the PasswordField is focused externally, then make sure the correct field is actually focused
            if newValue != nil {
                focus = showText ? .text : .secure
            }
        }
        // A settings window can remain visible without a scene phase change.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            if isSecret { showText = false }
        }
        .onChange(of: scenePhase) { _, newValue in
            if isSecret, newValue != .active {
                showText = false
            }
        }
        .onChange(of: showText) { _, newValue in
            if focus !=
                nil { // Prevents stealing focus to this field if another field is focused, or nothing is focused
                DispatchQueue.main.async { // Needed for general iOS 16 bug with focus
                    focus = newValue ? .text : .secure
                }
            }
        }
    }

    // MARK: Private

    private enum Focus {
        case secure, text
    }

    @State private var showText: Bool
    @FocusState private var focus: Focus?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.lineLimit) private var lineLimit

    private let isSecret: Bool
}

// MARK: - SecureInput_Previews

struct SecureInput_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            SecureTextField(
                title: "service.caiyun.name",
                placeholder: I18nHelper.localizedString("service.configuration.input.placeholder"),
                text: .constant("1234567")
            )
            .padding()
            .previewLayout(.fixed(width: 400, height: 100))

            SecureTextField(
                title: "service.caiyun.name",
                placeholder: I18nHelper.localizedString("service.configuration.input.placeholder"),
                text: .constant("")
            )
            .padding()
            .preferredColorScheme(.dark)
            .previewLayout(.fixed(width: 400, height: 100))
        }
    }
}
