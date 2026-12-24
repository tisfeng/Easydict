//
//  ScreenshotTab.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Defaults
import SwiftUI

// MARK: - ScreenshotTab

/// Primary settings tab for screenshot capture and OCR recognition.
struct ScreenshotTab: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                ShortcutRows(actions: [.snipTranslate, .silentScreenshotOCR])

                SheetChevronRow("setting.shortcuts.all", width: 560) {
                    OCRShortcutsSheet()
                }
            } header: {
                Text("shortcut.title")
            }

            Section {
                LabeledContent("setting.advance.ocr_service") {
                    if selectedOption?.sendsImages == true {
                        Text("setting.advance.ocr_service.remote")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Menu {
                        ForEach(options) { option in
                            Toggle(isOn: Binding(
                                get: { ocrServiceID == option.id },
                                set: { if $0 { ocrServiceID = option.id } }
                            )) {
                                Text(verbatim: option.enabled ? option.title : "\(option.title) — \(modelHint)")
                            }
                            .disabled(!option.enabled)
                        }
                    } label: {
                        Text(verbatim: selectedOption?.title ?? AppleService.shared.name())
                    }
                    .fixedSize()
                }
                .onAppear(perform: refreshOptions)
                .onReceive(
                    NotificationCenter.default.publisher(for: .cliModelsDidChange)
                        .merge(with: NotificationCenter.default.publisher(for: .serviceHasUpdated))
                        .receive(on: DispatchQueue.main)
                ) { _ in refreshOptions() }

                Text("setting.advance.ocr_service.description")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("setting.screenshot.auto_query_ocr_text", isOn: $autoQueryOCRText)
                Toggle("setting.screenshot.auto_copy_ocr_text", isOn: $autoCopyOCRText)
            } header: {
                Text("setting.advance.header.ocr_settings")
            }

            Section {
                SheetChevronRow("setting.screenshot.more_options", width: 560) {
                    OCROptionsSheet()
                }
            } header: {
                Text("setting.advanced")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @State private var options: [LanguageDetector.OCRServiceOption] = []

    @Default(.ocrServiceID) private var ocrServiceID
    @Default(.autoQueryOCRText) private var autoQueryOCRText
    @Default(.autoCopyOCRText) private var autoCopyOCRText

    private var selectedOption: LanguageDetector.OCRServiceOption? {
        options.first { $0.id == ocrServiceID }
    }

    private var modelHint: String { I18nHelper.localizedString("setting.advance.ocr_service.model_required") }

    private func refreshOptions() {
        options = LanguageDetector.ocrServiceOptions
        if selectedOption == nil {
            ocrServiceID = ServiceType.apple.rawValue
        }
    }
}

// MARK: - OCRShortcutsSheet

/// Displays additional OCR-related global shortcuts.
private struct OCRShortcutsSheet: View {
    var body: some View {
        Form {
            ShortcutListSection(
                "setting.screenshot.ocr_shortcuts.header",
                actions: [.screenshotOCR, .pasteboardOCR, .showOCRWindow]
            )
        }
        .formStyle(.grouped)
    }
}

// MARK: - OCROptionsSheet

/// Displays OCR fallback and screenshot UI options.
private struct OCROptionsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enableYoudaoOCR) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_youdao_ocr",
                        subtitleKey: "setting.advance.enable_youdao_ocr.description"
                    )
                }

                Toggle(isOn: $showOCRMenuItems) {
                    SettingRowLabel(
                        titleKey: "setting.advance.show_ocr_menu_items",
                        subtitleKey: "setting.advance.show_ocr_menu_items.description"
                    )
                }

                Toggle(isOn: $isScreenshotTipLayerHidden) {
                    SettingRowLabel(
                        titleKey: "setting.advance.hide_screenshot_tip_layer",
                        subtitleKey: "setting.advance.hide_screenshot_tip_layer.description"
                    )
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.enableYoudaoOCR) private var enableYoudaoOCR
    @Default(.showOCRMenuItems) private var showOCRMenuItems
    @Default(.isScreenshotTipLayerHidden) private var isScreenshotTipLayerHidden
}

#Preview {
    ScreenshotTab()
}
