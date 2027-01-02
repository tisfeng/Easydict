//
//  QueryInputToolbar.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

final class QueryInputToolbar: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [audio, copyButton, markdown, language, clear, arrow].forEach { addSubview($0) }
        audio.playStatus = { playing, button in
            let action = playing ? NSLocalizedString("query.stop_play_audio", comment: "") : NSLocalizedString(
                "query.play_audio",
                comment: ""
            )
            button.toolTip = "\(action), ⌘+S"
        }
        copyButton.toolTip = NSLocalizedString("query.copy_text", comment: "") + ", ⌘+⇧+C"
        updateArrow(collapsed: false)
        markdown.isHidden = true
        markdown.markdownEnabled = false
        clear.image = NSImage.querySymbol(.xmarkCircleFill)?.imageWithTintColor(.color(withHexString: "#868686"))
        clear.toolTip = NSLocalizedString("common.clear_all", comment: "") + ", ⌘+⇧+K"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    let audio = AudioButton(frame: .zero)
    let copyButton = CopyButton(frame: .zero)
    let markdown = MarkdownToggleButton(frame: .zero)
    let language = DetectedLanguageButton(frame: .zero)
    let clear = QueryButton(frame: .zero)

    let arrow = QueryButton(frame: .zero)

    var loadingWidth: CGFloat = 0 { didSet { needsLayout = true } }

    override func layout() {
        super.layout()
        audio.frame = NSRect(x: 6, y: 4, width: 24, height: 24)
        copyButton.frame = audio.frame.offsetBy(dx: 25, dy: 0)
        markdown.frame = copyButton.frame.offsetBy(dx: 25, dy: 0)
        arrow.frame = NSRect(x: bounds.width - 28, y: 4, width: 24, height: 24)
        clear.frame = arrow.frame.offsetBy(dx: -25, dy: 0)
        let x = (markdown.isHidden ? copyButton : markdown).frame.maxX + 6.5
        let width = min(language.intrinsicContentSize.width, max(0, clear.frame.minX - x - loadingWidth))
        let frame = NSRect(x: x, y: 6.5, width: width, height: 20)
        language.frame = backingAlignedRect(frame, options: .alignAllEdgesNearest)
    }

    func updateArrow(collapsed: Bool) {
        let image = NSImage(named: "arrow-left")?
            .queryImage(size: NSSize(width: 22, height: 22))
            .imageWithTintColor(.color(withHexString: "#868686"))
        arrow.image = collapsed ? image : image.map { icon in
            NSImage(size: icon.size, flipped: false) { rect in
                var transform = AffineTransform()
                transform.translate(x: rect.maxX, y: 0)
                transform.rotate(byDegrees: 90)
                (transform as NSAffineTransform).concat()
                icon.draw(in: rect)
                return true
            }
        }
        arrow.toolTip = collapsed ? NSLocalizedString("common.show", comment: "") : NSLocalizedString(
            "common.hide",
            comment: ""
        )
    }

    func refresh(model: QueryModel?, scroll: QueryTextScrollView) {
        markdown.isHidden = !scroll.canPreview
        markdown.markdownEnabled = scroll.isPreviewing
        language.isEnabled = model?.hasUserSourceLanguage != true
        language.showAutoLanguage = model?.showAutoLanguage == true
        language.detectedLanguage = model?.detectedLanguage ?? .auto
        needsLayout = true
    }
}
