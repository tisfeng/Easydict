//
//  AboutTab.swift
//  Easydict
//
//  Created by Kyle on 2023/10/29.
//  Copyright © 2023 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols
import SwiftUI

// MARK: - AboutInfo

private enum AboutInfo {
    static let contributorsURL = AppConstants.repoURL.appending(path: "graphs/contributors")

    /// Sponsorship section in the README of the current interface language.
    static var sponsorURL: URL {
        let usesChinese = [AppLanguage.simplifiedChinese, AppLanguage.traditionalChinese].contains(AppLanguage.current)
        let readme = usesChinese ? "README_ZH.md#%E8%B5%9E%E5%8A%A9%E6%94%AF%E6%8C%81" : "README.md#sponsor"
        return URL(string: "https://github.com/\(AppConstants.repoName)/blob/main/\(readme)")!
    }

    static let copyrightInfo = LocalizedStringResource(
        "NSHumanReadableCopyright",
        defaultValue: "Copyright © 2023-2026 tisfeng. All rights reserved.",
        table: "InfoPlist"
    )

    static var appName: String {
        Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "Easydict"
    }

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }

    static var versionDisplayText: LocalizedStringResource {
        if !build.isEmpty {
            return "setting.about.version_with_build \(version) \(build)"
        }
        return "setting.about.current_version \(version)"
    }

    static var copyableVersionText: String {
        build.isEmpty ? "\(appName) \(version)" : "\(appName) \(version) (\(build))"
    }
}

// MARK: - AboutTab

struct AboutTab: View {
    // MARK: Internal

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    Image(.logo)
                        .resizable()
                        .renderingMode(.original)
                        .frame(width: 104, height: 104)
                        .shadow(color: .black.opacity(0.15), radius: 2, x: 0, y: 1)

                    Text(AboutInfo.appName)
                        .font(.system(size: 26, weight: .semibold))

                    HStack(spacing: 6) {
                        Text(AboutInfo.versionDisplayText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        Button {
                            copyVersionInformation()
                        } label: {
                            Image(systemSymbol: didCopyVersion ? .checkmark : .docOnDoc)
                                .font(.system(size: 12))
                                .foregroundStyle(didCopyVersion ? .green : .secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("setting.about.copy_version")
                    }
                    .frame(minHeight: 20)

                    Text("setting.about.summary")
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            Section {
                AboutActionRow(
                    titleKey: "setting.about.github_link",
                    trailingText: AppConstants.repoName,
                    symbol: .arrowUpRight
                ) {
                    NSWorkspace.shared.open(AppConstants.repoURL)
                }

                AboutActionRow(
                    titleKey: "common.feedback",
                    symbol: .arrowUpRight
                ) {
                    NSWorkspace.shared.open(AppConstants.issuesURL)
                }

                AboutActionRow(
                    titleKey: "setting.about.contributor_link",
                    symbol: .arrowUpRight
                ) {
                    NSWorkspace.shared.open(AboutInfo.contributorsURL)
                }

                AboutActionRow(
                    titleKey: "setting.about.sponsor",
                    symbol: .arrowUpRight
                ) {
                    NSWorkspace.shared.open(AboutInfo.sponsorURL)
                }

                AboutActionRow(
                    titleKey: "setting.about.acknowledgements",
                    symbol: .chevronRight
                ) {
                    HostWindowManager.shared.showAcknowledgementsWindow()
                }
            } header: {
                Text("setting.about.community_and_support")
            } footer: {
                Text(AboutInfo.copyrightInfo)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 12)
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: Private

    @State private var didCopyVersion = false
    @State private var copyResetTask: Task<(), Never>?

    private func copyVersionInformation() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AboutInfo.copyableVersionText, forType: .string)
        didCopyVersion = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            didCopyVersion = false
        }
    }
}

// MARK: - AboutActionRow

private struct AboutActionRow: View {
    let titleKey: LocalizedStringKey
    var trailingText: String?
    let symbol: SFSymbol
    let action: () -> ()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(titleKey)

                Spacer(minLength: 8)

                if let trailingText {
                    Text(verbatim: trailingText)
                        .foregroundStyle(.secondary)
                }

                Image(systemSymbol: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - AboutPanelView

/// Compact horizontal About view used by the standalone About menu window (`600 × 220`).
struct AboutPanelView: View {
    var body: some View {
        HStack(alignment: .center, spacing: 30) {
            Image(.logo)
                .resizable()
                .renderingMode(.original)
                .frame(width: 100, height: 100)
                .shadow(color: .gray, radius: 1, x: 0, y: 0.8)
                .padding(.bottom, 2)
                .padding(.leading, 16)
                .padding(.trailing, 16)

            VStack(alignment: .leading) {
                VStack(alignment: .leading) {
                    Text(AboutInfo.appName)
                        .font(.system(size: 35, weight: .medium))
                        .padding(.bottom, 3)

                    Text("setting.about.current_version \(AboutInfo.version)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 29)

                    Text(AboutInfo.copyrightInfo)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 20)
                }

                HStack(spacing: 15) {
                    Button {
                        NSWorkspace.shared.open(AppConstants.repoURL)
                    } label: {
                        Label("setting.about.github_link", systemSymbol: .starFill)
                    }

                    Button {
                        NSWorkspace.shared.open(AboutInfo.contributorsURL)
                    } label: {
                        Label("setting.about.contributor_link", systemSymbol: .person3Fill)
                    }

                    Button {
                        HostWindowManager.shared.showAcknowledgementsWindow()
                    } label: {
                        Label("setting.about.acknowledgements", systemSymbol: .checkmarkSealFill)
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

#Preview("Settings About") {
    AboutTab()
}

#Preview("About Panel") {
    AboutPanelView()
}
