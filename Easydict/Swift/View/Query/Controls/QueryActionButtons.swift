//
//  QueryActionButtons.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

// MARK: - AudioButton

@objc(EZAudioButton)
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

    @objc var playAudioBlock: (() -> ())?

    @objc var audioPlayer: PronunciationPlayer? {
        didSet {
            guard oldValue !== audioPlayer else { return }
            audioPlayer?.playingBlock = { [weak self, weak current = audioPlayer] _ in
                guard self?.audioPlayer === current else { return }
                self?.updatePlayback()
            }
            updatePlayback()
        }
    }

    @objc var playStatus: ((Bool, AudioButton) -> ())? {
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
        image = icon?.imageWithTintColor(isDarkMode ? .ez_imageTintDark() : .ez_imageTintLight())
        toolTip = playing ? NSLocalizedString("stop_play_audio", comment: "") : NSLocalizedString(
            "play_audio",
            comment: ""
        )
        playStatus?(playing, self)
    }
}

// MARK: - CopyButton

@objc(EZCopyButton)
final class CopyButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = NSLocalizedString("copy_text", comment: "")
    }

    // MARK: Internal

    override func updateAppearance() {
        super.updateAppearance()
        let icon = NSImage(named: "copy")?.queryImage(size: NSSize(width: 16, height: 16))
        image = icon?.imageWithTintColor(isDarkMode ? .ez_imageTintDark() : .ez_imageTintLight())
    }
}

// MARK: - WordButton

@objc(EZBlueTextButton)
final class WordButton: QueryButton {
    override var title: String {
        get { attributedTitle.string }
        set {
            attributedTitle = NSAttributedString(string: newValue, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.ez_blueTitle(),
            ])
            sizeToFit()
            setFrameSize(intrinsicContentSize)
        }
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: size.width + expandValue, height: size.height + expandValue)
    }

    @objc let expandValue: CGFloat = 5
    @objc var fontSize: CGFloat = 14

    @objc var openURL: String? {
        didSet {
            guard let openURL, openURL.isURL(), let url = URL(string: openURL) else { return }
            clickBlock = { _ in NSWorkspace.shared.open(url) }
        }
    }
}

// MARK: - OpenLinkButton

@objc(EZOpenLinkButton)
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

    @objc var link: String? {
        didSet { isEnabled = link?.isEmpty == false }
    }

    static func open(_ link: String, in window: EZBaseQueryWindow?) {
        guard let window else { return }
        guard let controller = window.contentViewController as? QueryViewController else { return }
        let query = controller.session.model.inputText.trim()
        guard let url = Self.destination(link, query: query), NSWorkspace.shared.open(url) else { return }
        if !window.isPin, window.windowType != .main {
            EZWindowManager.shared().closeFloating(window.windowType)
        }
    }

    static func destination(_ link: String, query: String) -> URL? {
        if link == google, let url = query.detectLink() { return url }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let value = link.replacingOccurrences(of: "{Query}", with: encoded)
            .replacingOccurrences(of: "%@", with: encoded)
        return value.detectLink() ?? URL(string: value)
    }

    @objc
    func openLink() {
        guard let link, !link.isEmpty else { return }
        Self.open(link, in: window as? EZBaseQueryWindow)
    }
}

// MARK: - ReplaceTextButton

@objc(EZReplaceTextButton)
final class ReplaceTextButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = NSLocalizedString("replace_text", comment: "")
    }

    // MARK: Internal

    override func updateAppearance() {
        super.updateAppearance()
        image = NSImage.querySymbol(.arrowForwardSquare)?
            .imageWithTintColor(isDarkMode ? .ez_imageTintDark() : .ez_imageTintLight())
    }

    @objc
    func replaceSelectedText(_ text: String) {
        guard let window = window as? EZBaseQueryWindow else { return }
        EZWindowManager.shared().activeLastFrontmostApplication()
        let app = NSWorkspace.shared.frontmostApplication
        AnalyticsService.logEvent(withName: "replace_selected_text", parameters: [
            "floating_window_type": window.windowType.rawValue,
            "app_name": app?.localizedName ?? "",
            "bundle_id": app?.bundleIdentifier ?? "",
            "text_length": AnalyticsService.textLengthRange(text),
            "use_compatibility_mode": MyConfiguration.shared.enableCompatibilityReplace,
        ])
        Task { await SystemUtility.shared.insertText(text) }
    }
}

// MARK: - ServiceModelButton

@objc(EZModelButton)
final class ServiceModelButton: QueryButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .model
        cornerRadius = 3
        lineBreakMode = .byClipping
    }

    // MARK: Internal

    override var title: String {
        get { attributedTitle.string }
        set {
            attributedTitle = NSAttributedString(string: newValue, attributes: [
                .font: NSFont.systemFont(ofSize: 10),
                .foregroundColor: NSColor.mm_color(withHexString: isDarkMode ? "#6D6D6D" : "#666666"),
            ])
        }
    }

    override func updateAppearance() {
        super.updateAppearance()
        if !title.isEmpty { title = attributedTitle.string }
    }
}
