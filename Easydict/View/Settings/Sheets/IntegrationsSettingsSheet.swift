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
            } header: {
                Text("setting.advance.header.http_server")
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(cliStatusDescription)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        switch cliStatus {
                        case .installed:
                            Button("setting.cli.uninstall") {
                                uninstallCLI()
                            }
                        case .notInstalled:
                            Button("setting.cli.install") {
                                installCLI()
                            }
                        case .installedElsewhere:
                            Button("setting.cli.reinstall") {
                                installCLI()
                            }
                        case .binaryMissing, .conflictWithFile:
                            EmptyView()
                        }
                    }
                } label: {
                    SettingRowLabel(
                        titleKey: "setting.cli.install_title",
                        subtitleKey: "setting.cli.install_desc"
                    )
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Text(CLIInstaller.defaultLinkPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Button(copiedCLICommand ? "setting.cli.copied" : "setting.cli.copy_command") {
                            copyCLICommand()
                        }
                        .disabled(cliStatus != .notInstalled)
                    }
                } label: {
                    SettingRowLabel(titleKey: "setting.cli.path_title")
                }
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
        .onAppear {
            refreshCLIStatus()
        }
    }

    // MARK: Private

    @State private var cliStatus: CLIInstallStatus = CLIInstaller.currentStatus()
    @State private var copiedCLICommand = false

    @Default(.enableHTTPServer) private var enableHTTPServer
    @Default(.httpPort) private var httpPort
    @Default(.enableVocabularyNotebook) private var enableVocabularyNotebook
    @Default(.vocabularyNotebookDirectory) private var vocabularyNotebookDirectory

    private var cliStatusDescription: String {
        switch cliStatus {
        case .installed:
            String(localized: "setting.cli.status.installed")
        case .notInstalled:
            String(localized: "setting.cli.status.not_installed")
        case .installedElsewhere:
            String(localized: "setting.cli.status.other_version")
        case .conflictWithFile:
            String(localized: "setting.cli.status.conflict")
        case .binaryMissing:
            String(localized: "setting.cli.status.unavailable")
        }
    }

    /// The directory path shown in the picker row, or a placeholder when unset.
    private var displayedVocabularyNotebookDirectory: String {
        vocabularyNotebookDirectory.isEmpty
            ? I18nHelper.localizedString("setting.advance.vocabulary_notebook_directory_placeholder")
            : vocabularyNotebookDirectory
    }

    private func refreshCLIStatus() {
        cliStatus = CLIInstaller.currentStatus()
    }

    private func installCLI() {
        do {
            try CLIInstaller.install()
            refreshCLIStatus()
        } catch {
            showCLIErrorAlert(error)
        }
    }

    private func uninstallCLI() {
        do {
            try CLIInstaller.uninstall()
            refreshCLIStatus()
        } catch {
            showCLIErrorAlert(error)
        }
    }

    private func copyCLICommand() {
        CLIInstaller.manualInstallCommand.copyToPasteboard()
        copiedCLICommand = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copiedCLICommand = false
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
