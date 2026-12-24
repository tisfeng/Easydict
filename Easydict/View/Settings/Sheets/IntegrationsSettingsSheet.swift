//
//  IntegrationsSettingsSheet.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import SFSafeSymbols
import SwiftUI

// MARK: - IntegrationsSettingsSheet

struct IntegrationsSettingsSheet: View {
    // MARK: Internal

    let manageHTTPServices: () -> ()

    var body: some View {
        Form {
            Section {
                Toggle("setting.advance.enable_http_server", isOn: $enableHTTPServer)

                LabeledContent {
                    TextField(text: $httpPort, prompt: Text(verbatim: "8080")) {
                        EmptyView()
                    }
                    .frame(width: 100)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: httpPort) { newValue in
                        httpPort = newValue.filter { $0.isNumber }
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.advance.http_port",
                        subtitleKey: "setting.advance.http_port.description"
                    )
                }

                if enableHTTPServer, let listener = server.listener {
                    LabeledContent("setting.http.listening") {
                        Text(verbatim: listener.address).textSelection(.enabled)
                    }
                    if httpPort != listener.requestedPort {
                        Text("setting.http.pending")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent {
                        Button("setting.http.manage") {
                            dismiss()
                            DispatchQueue.main.async { manageHTTPServices() }
                        }
                    } label: {
                        Text("setting.http.allowed \(String(access.allowedServiceIDs.count))")
                    }
                    HTTPAccessNotice()
                }
            } header: {
                Text("setting.advance.header.http_server")
            }

            Section {
                Toggle(isOn: $enableVocabularyNotebook) {
                    SettingRowLabel(
                        titleKey: "setting.advance.vocabulary_notebook",
                        subtitleKey: "setting.advance.vocabulary_notebook.description"
                    )
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Text(displayedVocabularyNotebookDirectory)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Button("setting.advance.vocabulary_notebook_choose_directory") {
                            chooseVocabularyNotebookDirectory()
                        }
                    }
                } label: {
                    SettingRowLabel(titleKey: "setting.advance.vocabulary_notebook_directory")
                }
                .disabled(!enableVocabularyNotebook)
            } header: {
                Text("setting.advance.header.vocabulary_notebook")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var server = VaporServer.shared
    @ObservedObject private var access = HTTPTranslationAccess.shared

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort
    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    /// The directory path shown in the picker row, or a placeholder when unset.
    private var displayedVocabularyNotebookDirectory: String {
        vocabularyNotebookDirectory.isEmpty
            ? I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_placeholder")
            : vocabularyNotebookDirectory
    }

    /// Presents an `NSOpenPanel` for choosing the vocabulary notebook directory.
    private func chooseVocabularyNotebookDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = I18nHelper.localizedString("setting.advance.vocabulary_notebook_choose_directory")

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        let directory = url.path
        guard FileManager.default.isWritableFile(atPath: directory) else {
            let alert = NSAlert()
            alert.messageText = I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_not_writable")
            alert.addButton(withTitle: I18nHelper.localizedString("common.ok"))
            alert.runModal()
            return
        }

        vocabularyNotebookDirectory = directory
    }
}
