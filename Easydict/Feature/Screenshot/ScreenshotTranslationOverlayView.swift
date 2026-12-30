//
//  ScreenshotTranslationOverlayView.swift
//  Easydict
//
//  Created by bsythegreat on 2026/7/30.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols
import SwiftUI

// MARK: - ScreenshotTranslationOverlayView

/// Renders translated labels and provides pan and zoom interaction for side-by-side results.
struct ScreenshotTranslationOverlayView: View {
    // MARK: Internal

    let content: ScreenshotTranslationContent
    let mode: ScreenshotTranslateDisplayMode
    let close: () -> ()

    var body: some View {
        GeometryReader { geometry in
            canvas.overlay(alignment: closeAlignment(in: geometry.size)) {
                Button(action: close) {
                    Image(systemSymbol: .xmarkCircleFill)
                        .font(.system(size: Self.closeButtonSize))
                        .foregroundStyle(.white, .black.opacity(0.65))
                }
                .buttonStyle(.plain)
                .padding(Self.closeButtonPadding)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .stroke(.white.opacity(0.35), lineWidth: 1)
        }
    }

    // MARK: Private

    private static let closeButtonSize: CGFloat = 20
    private static let closeButtonPadding: CGFloat = 8
    fileprivate static let closeButtonExtent = closeButtonSize + 2 * closeButtonPadding

    @ViewBuilder
    private var canvas: some View {
        if mode == .imageSideBySide {
            ScreenshotTranslationZoomView(content: content)
        } else {
            ScreenshotTranslationCanvas(content: content)
        }
    }

    /// Move the control instead of expanding a short label into the next OCR region.
    private func closeAlignment(in size: CGSize) -> Alignment {
        let edge = Self.closeButtonExtent
        let origin = CGRect(x: 0, y: 0, width: edge, height: edge)
        let rects = content.items.lazy.map { $0.displayRect(in: size) }
        let requiredWidth = edge + ScreenshotTranslationItem.minimumWidth
        guard rects.contains(where: { $0.intersects(origin) && $0.maxX < requiredWidth }) else {
            return .topLeading
        }

        let right = size.width - edge
        let bottom = size.height - edge
        let corners: [(Alignment, CGRect)] = [
            (.bottomLeading, origin.offsetBy(dx: 0, dy: bottom)),
            (.topTrailing, origin.offsetBy(dx: right, dy: 0)),
            (.bottomTrailing, origin.offsetBy(dx: right, dy: bottom)),
        ]
        return corners.first { _, corner in
            !rects.contains { $0.intersects(corner) }
        }?.0 ?? .topLeading
    }
}

// MARK: - ScreenshotTranslationZoomView

/// Wraps the side-by-side result in a native scroll view for cursor-anchored trackpad zooming.
private struct ScreenshotTranslationZoomView: NSViewRepresentable {
    let content: ScreenshotTranslationContent

    func makeNSView(context: Context) -> ScreenshotTranslationScrollView {
        ScreenshotTranslationScrollView(content: content)
    }

    func updateNSView(_ scrollView: ScreenshotTranslationScrollView, context: Context) {
        scrollView.update(content)
    }
}

// MARK: - ScreenshotTranslationScrollView

/// Provides native pinch-to-zoom and two-finger panning while keeping the pointer as zoom anchor.
private final class ScreenshotTranslationScrollView: NSScrollView {
    // MARK: Lifecycle

    init(content: ScreenshotTranslationContent) {
        self.hostingView = ScreenshotTranslationDocumentView(rootView: ScreenshotTranslationCanvas(content: content))
        super.init(frame: .zero)

        allowsMagnification = true
        minMagnification = 1
        maxMagnification = 4
        magnification = 1
        drawsBackground = false
        hasHorizontalScroller = false
        hasVerticalScroller = false
        autohidesScrollers = true
        documentView = hostingView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Internal

    override func layout() {
        super.layout()
        hostingView.frame = CGRect(origin: .zero, size: contentSize)
    }

    func update(_ content: ScreenshotTranslationContent) {
        hostingView.rootView = ScreenshotTranslationCanvas(content: content)
    }

    // MARK: Private

    private let hostingView: ScreenshotTranslationDocumentView
}

// MARK: - ScreenshotTranslationDocumentView

/// The scroll view receives trackpad gestures, while the document handles mouse drags.
private final class ScreenshotTranslationDocumentView: NSHostingView<ScreenshotTranslationCanvas> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            enclosingScrollView?.setMagnification(1, centeredAt: convert(event.locationInWindow, from: nil))
        } else {
            window?.performDrag(with: event)
        }
    }
}

// MARK: - ScreenshotTranslationCanvas

/// Draws a translated screenshot at any size while preserving OCR bounding-box positions.
private struct ScreenshotTranslationCanvas: View {
    // MARK: Internal

    let content: ScreenshotTranslationContent

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Image(nsImage: content.image)
                    .resizable()
                    .frame(width: geometry.size.width, height: geometry.size.height)

                ForEach(content.items) { item in
                    let rect = item.displayRect(in: geometry.size)
                    let textHeight = item.boundingBox.height * geometry.size.height
                    let inset = leadingInset(for: rect)
                    Text(item.text)
                        .font(.system(size: max(11, min(textHeight * 0.72, 28))))
                        .lineLimit(nil)
                        .minimumScaleFactor(0.35)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .padding(.leading, inset)
                        .frame(
                            width: rect.width,
                            height: rect.height,
                            alignment: .leading
                        )
                        .background {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(.regularMaterial)
                        }
                        .position(x: rect.midX, y: rect.midY)
                }
            }
        }
    }

    // MARK: Private

    private func leadingInset(for rect: CGRect) -> CGFloat {
        let edge = ScreenshotTranslationOverlayView.closeButtonExtent
        guard rect.minY < edge, rect.maxX >= edge + ScreenshotTranslationItem.minimumWidth else { return 0 }
        return max(0, edge - rect.minX)
    }
}

private extension ScreenshotTranslationItem {
    static let minimumWidth: CGFloat = 24

    func displayRect(in size: CGSize) -> CGRect {
        let width = min(size.width, max(Self.minimumWidth, boundingBox.width * size.width))
        let height = min(size.height, max(18, boundingBox.height * size.height))
        let x = boundingBox.midX * size.width - width / 2
        let y = (1 - boundingBox.midY) * size.height - height / 2
        return CGRect(
            x: min(max(0, x), size.width - width),
            y: min(max(0, y), size.height - height),
            width: width,
            height: height
        )
    }
}
