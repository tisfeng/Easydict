//
//  ScreenshotTab.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/10.
//  Copyright © 2026 izual. All rights reserved.
//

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
                Text("shortcut")
            }

            Section {
                Picker("setting.advance.ocr_service", selection: $ocrServiceID) {
                    Text("setting.advance.ocr_service.apple").tag(ServiceType.apple.rawValue)
                    ForEach(DetectManager.ocrServiceIDs, id: \.self) { identifier in
                        if let metadata = QueryServiceFactory.shared.metadata(withTypeId: identifier) {
                            Text(metadata.title).tag(identifier)
                        }
                    }
                }
                .onAppear {
                    if !DetectManager.ocrServiceIDs.contains(ocrServiceID) {
                        ocrServiceID = ServiceType.apple.rawValue
                    }
                }

                Text("setting.advance.ocr_service.description")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Toggle("auto_query_ocr_text", isOn: $autoQueryOCRText)
                Toggle("auto_copy_ocr_text", isOn: $autoCopyOCRText)
            } header: {
                Text("setting.advance.header.ocr_settings")
            }

            Section {
                SheetChevronRow("setting.screenshot.more_options", width: 560) {
                    OCROptionsSheet()
                }
            } header: {
                Text("advanced")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.ocrServiceID) private var ocrServiceID
    @Default(.autoQueryOCRText) private var autoQueryOCRText
    @Default(.autoCopyOCRText) private var autoCopyOCRText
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

/// Displays advanced OCR fallback, normalization, and screenshot UI options.
private struct OCROptionsSheet: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enableYoudaoOCR) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_youdao_ocr",
                        subtitleKey: "setting.advance.enable_youdao_ocr_desc"
                    )
                }

                Toggle(isOn: $enableOCRTextNormalization) {
                    SettingRowLabel(
                        titleKey: "setting.advance.enable_ocr_text_normalization",
                        subtitleKey: "setting.advance.enable_ocr_text_normalization_desc"
                    )
                }

                Toggle(isOn: $showOCRMenuItems) {
                    SettingRowLabel(
                        titleKey: "setting.advance.show_ocr_menu_items",
                        subtitleKey: "setting.advance.show_ocr_menu_items_desc"
                    )
                }

                Toggle(isOn: $isScreenshotTipLayerHidden) {
                    SettingRowLabel(
                        titleKey: "setting.advance.hide_screenshot_tip_layer",
                        subtitleKey: "setting.advance.hide_screenshot_tip_layer_desc"
                    )
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Default(.enableYoudaoOCR) private var enableYoudaoOCR
    @Default(.enableOCRTextNormalization) private var enableOCRTextNormalization
    @Default(.showOCRMenuItems) private var showOCRMenuItems
    @Default(.isScreenshotTipLayerHidden) private var isScreenshotTipLayerHidden
}

#Preview {
    ScreenshotTab()
}
