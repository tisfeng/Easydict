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

                SheetChevronRow("setting.shortcuts.all") {
                    OCRShortcutsSheet()
                }
            } header: {
                Text("shortcut.title")
            }

            Section {
                LabeledContent("setting.advance.ocr_service") {
                    if selectedOption?.sendsImages == true {
                        Text("setting.advance.ocr_service.remote")
                            .font(.subheadline)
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
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker(selection: $screenshotTranslateDisplayMode) {
                    ForEach(ScreenshotTranslateDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.localizedStringResource).tag(mode)
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.advance.screenshot_translate_display_mode",
                        subtitleKey: "setting.advance.screenshot_translate_display_mode_desc"
                    )
                }

                Picker(selection: $screenshotOverlayDismissMode) {
                    ForEach(ScreenshotOverlayDismissMode.allCases, id: \.self) { mode in
                        Text(mode.localizedStringResource).tag(mode)
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.advance.screenshot_overlay_dismiss_mode",
                        subtitleKey: "setting.advance.screenshot_overlay_dismiss_mode_desc"
                    )
                }

                Toggle(isOn: $allowMultipleScreenshotOverlays) {
                    SettingRowLabel(
                        titleKey: "setting.advance.allow_multiple_screenshot_overlays",
                        subtitleKey: "setting.advance.allow_multiple_screenshot_overlays_desc"
                    )
                }

                Toggle("setting.screenshot.auto_query_ocr_text", isOn: $autoQueryOCRText)
                Toggle("setting.screenshot.auto_copy_ocr_text", isOn: $autoCopyOCRText)
            } header: {
                Text("setting.advance.header.ocr_settings")
            }

            Section {
                SheetChevronRow("setting.screenshot.more_options") {
                    OCROptionsSheet()
                }
            } header: {
                Text("setting.advanced")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @State private var options: [OCRController.OCRServiceOption] = []

    @Default(.screenshotTranslateDisplayMode) private var screenshotTranslateDisplayMode
    @Default(.screenshotOverlayDismissMode) private var screenshotOverlayDismissMode
    @Default(.allowMultipleScreenshotOverlays) private var allowMultipleScreenshotOverlays
    @Default(.ocrServiceID) private var ocrServiceID
    @Default(.autoQueryOCRText) private var autoQueryOCRText
    @Default(.autoCopyOCRText) private var autoCopyOCRText

    private var selectedOption: OCRController.OCRServiceOption? {
        options.first { $0.id == ocrServiceID }
    }

    private var modelHint: String { I18nHelper.localizedString("setting.advance.ocr_service.model_required") }

    private func refreshOptions() {
        options = OCRController.ocrServiceOptions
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

/// Controls OCR menu items and screenshot tips.
private struct OCROptionsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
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

    @Default(.showOCRMenuItems) private var showOCRMenuItems
    @Default(.isScreenshotTipLayerHidden) private var isScreenshotTipLayerHidden
}

#Preview {
    ScreenshotTab()
}
