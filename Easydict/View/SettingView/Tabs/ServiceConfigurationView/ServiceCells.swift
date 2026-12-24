//
//  ServiceConfigurationCells.swift
//  Easydict
//
//  Created by phlpsong on 2024/1/31.
//  Copyright © 2024 izual. All rights reserved.
//

import Combine
import Defaults
import SwiftUI

// MARK: - SecureInputCell

struct SecureInputCell: View {
    // MARK: Lifecycle

    init(
        textFieldTitleKey: LocalizedStringKey,
        key: Defaults.Key<String>,
        placeholder: String = String(localized: "service.configuration.input.placeholder"),
        isSecret: Bool = true
    ) {
        self.textFieldTitleKey = textFieldTitleKey
        self.placeholder = placeholder
        _value = .init(key)
        self.isSecret = isSecret
    }

    // MARK: Internal

    let isSecret: Bool
    @Default var value: String
    let textFieldTitleKey: LocalizedStringKey
    let placeholder: String

    var body: some View {
        SecureTextField(title: textFieldTitleKey, placeholder: placeholder, text: $value, isSecret: isSecret)
            // Reset the reveal button when switching away from a retained service pane.
            .id(resetID)
            .onReceive(servicePaneDidHide) {
                if isSecret { resetID = UUID() }
            }
    }

    // MARK: Private

    @Environment(\.servicePaneDidHide) private var servicePaneDidHide
    @State private var resetID = UUID()
}

// MARK: - InputCell

struct InputCell: View {
    // MARK: Lifecycle

    init(
        textFieldTitleKey: LocalizedStringKey,
        key: Defaults.Key<String>,
        placeholder: LocalizedStringKey,
        limitLength: Int = Int.max
    ) {
        self.textFieldTitleKey = textFieldTitleKey
        self.placeholder = placeholder
        _value = .init(key)
        self.limitLength = limitLength
    }

    // MARK: Internal

    @Default var value: String
    let textFieldTitleKey: LocalizedStringKey
    let placeholder: LocalizedStringKey

    var limitLength: Int

    var body: some View {
        TextField(textFieldTitleKey, text: $value, prompt: Text(placeholder))
            .onReceive(Just(value)) { _ in
                limit(limitLength)
            }
    }

    // MARK: Private

    private func limit(_ max: Int) {
        if value.count > max {
            value = String(value.prefix(max))
        }
    }
}

// MARK: - StaticPickerCell

struct StaticPickerCell<T: Hashable & Defaults.Serializable & EnumLocalizedStringConvertible>: View {
    // MARK: Lifecycle

    init(titleKey: LocalizedStringKey, key: Defaults.Key<T>, values: [T]) {
        self.titleKey = titleKey
        self.values = values
        _value = .init(key)
    }

    // MARK: Internal

    @Default var value: T
    let titleKey: LocalizedStringKey
    let values: [T]

    var body: some View {
        Picker(titleKey, selection: $value) {
            ForEach(values, id: \.self) { value in
                Text(value.title)
            }
        }
    }
}

// MARK: - PickerCell

struct PickerCell<T: Hashable & Defaults.Serializable & EnumLocalizedStringConvertible>: View {
    // MARK: Lifecycle

    init(titleKey: LocalizedStringKey, selectionKey: Defaults.Key<T>, valuesKey: Defaults.Key<[T]>) {
        self.titleKey = titleKey
        _selection = .init(selectionKey)
        _values = .init(valuesKey)
    }

    // MARK: Internal

    let titleKey: LocalizedStringKey

    @Default var selection: T
    @Default var values: [T]

    var body: some View {
        Picker(titleKey, selection: $selection) {
            ForEach(values, id: \.self) { value in
                Text(value.title)
            }
        }
    }
}

// MARK: - StringToggleCell

/// Keep legacy string preferences in sync across retained service panes.
struct StringToggleCell: View {
    // MARK: Lifecycle

    init(titleKey: LocalizedStringKey, key: Defaults.Key<String>) {
        self.titleKey = titleKey
        self._value = .init(key)
    }

    // MARK: Internal

    let titleKey: LocalizedStringKey

    var body: some View {
        Toggle(titleKey, isOn: Binding(
            get: { value == "1" },
            set: { value = $0 ? "1" : "0" }
        ))
    }

    // MARK: Private

    @Default private var value: String
}

// MARK: - ToggleCell

struct ToggleCell: View {
    // MARK: Lifecycle

    init(titleKey: LocalizedStringKey, key: Defaults.Key<Bool>, footnote: LocalizedStringKey? = nil) {
        self.titleKey = titleKey
        self.footnote = footnote
        self._value = .init(key)
    }

    // MARK: Internal

    let titleKey: LocalizedStringKey
    let footnote: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(titleKey, isOn: $value)

            if let footnote {
                Text(footnote)
                    .font(.footnote)
                    .foregroundStyle(.gray)
            }
        }
    }

    // MARK: Private

    @Default private var value: Bool
}
