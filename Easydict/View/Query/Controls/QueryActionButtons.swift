//
//  QueryActionButtons.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

// MARK: - AudioButton

final class AudioButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clickBlock = { [weak self] _ in
            guard let self else { return }
            if audioPlayer?.isPlaying == true {
                audioPlayer?.stop()
            } else {
                playAudioBlock?()
            }
        }
        updatePlayback()
    }

    // MARK: Internal

    var playAudioBlock: (() -> ())?

    var audioPlayer: PronunciationPlayer? {
        didSet {
            guard oldValue !== audioPlayer else { return }
            audioPlayer?.playingBlock = { [weak self, weak current = audioPlayer] _ in
                guard self?.audioPlayer === current else { return }
                self?.updatePlayback()
            }
            updatePlayback()
        }
    }

    var playStatus: ((Bool, AudioButton) -> ())? {
        didSet { updatePlayback() }
    }

    override func updateAppearance() {
        super.updateAppearance()
        updatePlayback()
    }

    // MARK: Private

    private func updatePlayback() {
        let playing = audioPlayer?.isPlaying == true
        let icon = playing ? NSImage.querySymbol(.pauseCircle) : NSImage(named: "audio")
        image = icon?.imageWithTintColor(queryColors.tint)
        toolTip = playing ? NSLocalizedString("query.stop_play_audio", comment: "") : NSLocalizedString(
            "query.play_audio",
            comment: ""
        )
        playStatus?(playing, self)
    }
}

// MARK: - CopyButton

final class CopyButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = NSLocalizedString("query.copy_text", comment: "")
    }

    // MARK: Internal

    override func updateAppearance() {
        super.updateAppearance()
        let icon = NSImage(named: "copy")?.queryImage(size: NSSize(width: 16, height: 16))
        image = icon?.imageWithTintColor(queryColors.tint)
    }
}

// MARK: - WordButton

final class WordButton: QueryButton {
    override var title: String {
        get { attributedTitle.string }
        set {
            attributedTitle = NSAttributedString(string: newValue, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: QueryColors.link,
            ])
            sizeToFit()
            setFrameSize(intrinsicContentSize)
        }
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + expandValue, height: size.height + expandValue)
    }

    let expandValue: CGFloat = 5
    var fontSize: CGFloat = 14

    var openURL: String? {
        didSet {
            clickBlock = nil
            guard let openURL, openURL.isURL(), let url = URL(string: openURL) else { return }
            clickBlock = { _ in NSWorkspace.shared.open(url) }
        }
    }
}

// MARK: - OpenLinkButton

final class OpenLinkButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .link
        clickBlock = { [weak self] _ in self?.openLink() }
    }

    // MARK: Internal

    static let google = "https://www.google.com/search?q=%@"
    static let eudic = "eudic://dict/%@"
    static let dictionary = "dict://%@"

    var link: String? {
        didSet { isEnabled = link?.isEmpty == false }
    }

    static func open(_ link: String, in window: QueryWindow?) {
        guard let window else { return }
        let query = window.controller.session.model.inputText.trim()
        guard let url = Self.destination(link, query: query), NSWorkspace.shared.open(url) else { return }
        if !window.isPinned, window.windowType != .main {
            QueryWindowManager.shared.close(window)
        }
    }

    static func destination(_ link: String, query: String) -> URL? {
        if link == google, let url = query.detectLink() { return url }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let value = link.replacingOccurrences(of: "{Query}", with: encoded)
            .replacingOccurrences(of: "%@", with: encoded)
        return value.detectLink() ?? URL(string: value)
    }

    func openLink() {
        guard let link, !link.isEmpty else { return }
        Self.open(link, in: window as? QueryWindow)
    }
}

// MARK: - ReplaceTextButton

final class ReplaceTextButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = NSLocalizedString("query.replace_text", comment: "")
    }

    // MARK: Internal

    override func updateAppearance() {
        super.updateAppearance()
        image = NSImage.querySymbol(.arrowForwardSquare)?
            .imageWithTintColor(queryColors.tint)
    }

    func replaceSelectedText(_ text: String) {
        guard let window = window as? QueryWindow else { return }
        QueryWindowManager.shared.activeLastFrontmostApplication()
        let app = NSWorkspace.shared.frontmostApplication
        AnalyticsService.logEvent(withName: "replace_selected_text", parameters: [
            "floating_window_type": window.windowType.rawValue,
            "app_name": app?.localizedName ?? "",
            "bundle_id": app?.bundleIdentifier ?? "",
            "text_length": AnalyticsService.textLengthRange(text),
            "use_compatibility_mode": AppConfiguration.shared.enableCompatibilityReplace,
        ])
        Task { await SystemUtility.shared.insertText(text) }
    }
}

// MARK: - ServiceModelButton

final class ServiceModelButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .model
        lineBreakMode = .byTruncatingMiddle
    }

    // MARK: Internal

    override var title: String {
        get { attributedTitle.string }
        set {
            attributedTitle = NSAttributedString(string: newValue, attributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: queryColors.text.withAlphaComponent(0.7),
            ])
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributedTitle.size().width) + 2 * 5, height: 18)
    }

    override func updateAppearance() {
        super.updateAppearance()
        if !title.isEmpty { title = attributedTitle.string }
    }
}
