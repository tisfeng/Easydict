//
//  QueryButton.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

// MARK: - QueryButton

/// A borderless AppKit button with the query window's hover and press colors.
@objc(EZButton)
class QueryButton: NSButton {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        super.title = ""
        isBordered = false
        setButtonType(.momentaryPushIn)
        bezelStyle = .smallSquare
        imageScaling = .scaleProportionallyDown
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = cornerRadius
        action = #selector(clicked)
        target = self
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .enabledDuringMouseDrag, .activeAlways],
            owner: self, userInfo: nil
        ))
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    enum Style {
        case standard
        case link
        case language
        case model

        // MARK: Internal

        func color(dark: Bool, pressed: Bool, hovered: Bool) -> NSColor {
            let hex: String
            switch self {
            case .link, .standard:
                guard pressed || hovered else { return .clear }
                if !dark {
                    hex = pressed ? "#DADADA" : "#E6E6E6"
                } else if self == .link {
                    hex = pressed ? "#525252" : "#3F3F3F"
                } else {
                    hex = pressed ? "#484848" : "#3D3F3F"
                }
            case .language:
                if dark {
                    hex = pressed ? "#585A5C" : hovered ? "#47494A" : "#3D3E3F"
                } else {
                    hex = pressed ? "#CCCCCC" : hovered ? "#DCDCDC" : "#E8E8E8"
                }
            case .model:
                if dark {
                    hex = pressed ? "#585A5C" : hovered ? "#3D3D3D" : "#202020"
                } else {
                    hex = pressed ? "#B4B4B4" : hovered ? "#D2D2D2" : "#E2E2E2"
                }
            }
            return .mm_color(withHexString: hex)
        }
    }

    @objc var clickBlock: ((QueryButton) -> ())?
    var onPress: (() -> ())?
    var onCancelPress: (() -> ())?

    var style = Style.standard { didSet { updateAppearance() } }
    @objc var cornerRadius: CGFloat = 5 { didSet { layer?.cornerRadius = cornerRadius } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = isEnabled
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        onPress?()
    }

    override func mouseDragged(with event: NSEvent) {
        hovered = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = hovered && isEnabled
    }

    override func mouseUp(with event: NSEvent) {
        pressed = false
        hovered = bounds.contains(convert(event.locationInWindow, from: nil))
        guard isEnabled, hovered else {
            onCancelPress?()
            return
        }
        _ = sendAction(action, to: target)
    }

    @objc
    static func symbol(_ name: String) -> QueryButton {
        let button = QueryButton(frame: .zero)
        button.image = NSImage.querySymbol(SFSymbol(rawValue: name))
        button.image?.isTemplate = true
        return button
    }

    func updateAppearance() {
        contentTintColor = isDarkMode ? .ez_imageTintDark() : .ez_imageTintLight()
        updateBackground()
    }

    // MARK: Private

    private var hovered = false { didSet { updateBackground() } }
    private var pressed = false { didSet { updateBackground() } }

    @objc
    private func clicked() {
        clickBlock?(self)
    }

    private func updateBackground() {
        layer?.backgroundColor = style.color(dark: isDarkMode, pressed: pressed, hovered: hovered).cgColor
    }
}

extension NSImage {
    func queryImage(size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    static func querySymbol(_ name: SFSymbol, size: CGFloat = 16) -> NSImage? {
        NSImage(systemSymbol: name)
            .withSymbolConfiguration(.init(scale: .small))?
            .queryImage(size: NSSize(width: size, height: size))
    }
}
