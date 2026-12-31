//
//  IntegrationsSettingsSheet.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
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
                    TextField("setting.advance.http_port", text: $httpPort, prompt: Text(verbatim: "8080"))
                        .labelsHidden()
                        .frame(width: 100)
                        .fixedSize(horizontal: true, vertical: false)
                        .onChange(of: httpPort) { _, newValue in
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
                Toggle(isOn: Binding(get: { cliInstaller.status == .installed }, set: setCLIEnabled)) {
                    SettingRowLabel(titleKey: "setting.cli.enable", subtitleKey: cliDescription)
                }
                .disabled(!cliInstaller.canChange)
            } header: {
                Text("setting.cli.header")
            }

            Section {
                Toggle(isOn: $enableVocabularyNotebook) {
                    SettingRowLabel(
                        titleKey: "setting.advance.vocabulary_notebook",
                        subtitleKey: "setting.advance.vocabulary_notebook.description"
                    )
                }

                if enableVocabularyNotebook {
                    LabeledContent("setting.advance.vocabulary_notebook_directory") {
                        HStack(spacing: 8) {
                            Text((directoryURL.path as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(directoryURL.path)

                            SettingsIconButton(
                                "setting.advance.vocabulary_notebook_directory_open",
                                systemSymbol: .folder,
                                action: openVocabularyDirectory
                            )

                            Button("setting.advance.vocabulary_notebook_choose_directory") {
                                chooseVocabularyNotebookDirectory()
                            }

                            if !vocabularyNotebookDirectory.isEmpty {
                                SettingsIconButton(
                                    "setting.advance.vocabulary_notebook_directory_reset",
                                    systemSymbol: .arrowCounterclockwise
                                ) {
                                    vocabularyNotebookDirectory = ""
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("setting.advance.header.vocabulary_notebook")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            cliInstaller.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            cliInstaller.refresh()
        }
    }

    // MARK: Private

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var server = VaporServer.shared
    @ObservedObject private var access = HTTPTranslationAccess.shared
    @ObservedObject private var cliInstaller = CLIInstaller.shared

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort
    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    private var cliDescription: LocalizedStringKey {
        switch cliInstaller.status {
        case .installed, .notInstalled:
            "setting.cli.enable.description"
        case .installedElsewhere:
            "setting.cli.status.other_version"
        case .conflictWithFile:
            "setting.cli.status.conflict"
        case .binaryMissing:
            "setting.cli.status.unavailable"
        }
    }

    private var directoryURL: URL {
        AppPathManager.current.vocabularyDirectory(customPath: vocabularyNotebookDirectory)
    }

    private func openVocabularyDirectory() {
        do {
            try AppPathManager.current.ensureDirectoryExists(at: directoryURL)
            if !NSWorkspace.shared.open(directoryURL) {
                throw CocoaError(.fileReadUnknown)
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func setCLIEnabled(_ enabled: Bool) {
        Task { @MainActor in
            do {
                try await cliInstaller.setEnabled(enabled)
            } catch CocoaError.userCancelled {
                return
            } catch {
                showCLIErrorAlert(error)
            }
        }
    }

    private func showCLIErrorAlert(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "setting.cli.header")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: I18nHelper.localizedString("common.ok"))
        alert.runModal()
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
