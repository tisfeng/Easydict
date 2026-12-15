//
//  LoadingDotsView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

/// Five orange dots with staggered pulses. No timers survive a stopped or recycled row.
@objc(EZLoadingAnimationView)
final class LoadingDotsView: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        for dot in dots {
            dot.backgroundColor = NSColor.mm_color(withHexString: "#FF8E27").cgColor
            dot.cornerRadius = 2
            dot.bounds.size = NSSize(width: 4, height: 4)
            dot.opacity = 0
            layer?.addSublayer(dot)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override var intrinsicContentSize: NSSize { NSSize(width: 52, height: 30) }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, dot) in dots.enumerated() {
            dot.position = CGPoint(x: 6 + i * 10, y: Int(bounds.midY))
        }
        CATransaction.commit()
    }

    @objc
    func startLoading(_ loading: Bool) {
        guard loading == isHidden else { return }
        isHidden = !loading
        let now = CACurrentMediaTime()
        for (index, dot) in dots.enumerated() {
            dot.removeAllAnimations()
            guard loading else { continue }
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [1, 2, 1]
            scale.duration = 0.5
            let visible = CABasicAnimation(keyPath: "opacity")
            visible.fromValue = 1
            visible.toValue = 1
            visible.duration = 0.5
            let pulse = CAAnimationGroup()
            pulse.animations = [scale, visible]
            pulse.beginTime = now + Double(index) * 0.12
            pulse.duration = 1.28
            pulse.repeatCount = .infinity
            dot.add(pulse, forKey: "pulse")
        }
    }

    // MARK: Private

    private let dots = (0 ..< 5).map { _ in CALayer() }
}
