//
//  AnkiHTMLPreview.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/26.
//  Copyright © 2026 izual. All rights reserved.
//

import SwiftUI
import WebKit

// MARK: - AnkiHTMLPreview

/// One immutable field or dictionary variable. The enclosing form owns vertical scrolling.
struct AnkiHTMLPreview: View {
    // MARK: Internal

    let html: String

    var body: some View {
        Document(html: html, height: $height)
            .frame(maxWidth: .infinity)
            .frame(height: height)
    }

    // MARK: Private

    @State private var height: CGFloat = 18
}

// MARK: - Document

private struct Document: NSViewRepresentable {
    // MARK: Internal

    let html: String

    @Binding var height: CGFloat

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        let controller = view.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "previewHeight", contentWorld: .defaultClient)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(height: $height)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let controller = configuration.userContentController
        controller.add(context.coordinator, contentWorld: .defaultClient, name: "previewHeight")
        controller.addUserScript(WKUserScript(
            source: Self.measurement,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        ))

        let view = PreviewWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        // With page JavaScript disabled WebKit strips srcdoc during parsing. Restore only
        // DictionaryHTMLRenderer's embedded entries from the isolated client world.
        let content = html.replacingOccurrences(
            of: #"<iframe class="custom-iframe-container" srcdoc="#,
            with: #"<iframe class="custom-iframe-container" data-entry="#
        )
        view.loadHTMLString(Self.header + content, baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    // MARK: Private

    /// Apply restrictions before any template markup, including styles and embedded entries.
    private static let header = """
    <!doctype html>
    <meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline' data:;
        img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
    <style>
      :root { color-scheme: light dark; overflow: hidden; }
      body { display: flow-root; margin: 0; font: 13px -apple-system; color: CanvasText;
             background: Canvas; overflow-wrap: anywhere; }
      img, video, svg { max-width: 100%; }
      pre { white-space: pre-wrap; }
    </style>
    """

    /// Only this isolated script runs. Apple Dictionary embeds each entry in a srcdoc frame.
    private static let measurement = """
    (() => {
        const observe = (body, update) => {
            const page = body.ownerDocument.defaultView;
            let width, height, previousTime, feedback = 0;
            body.addEventListener('toggle', () => feedback = 0, true);
            new ResizeObserver(() => {
                // Viewport-relative CSS (e.g. 100vh plus padding) can otherwise grow forever.
                const resized = width === page.innerWidth && height !== page.innerHeight;
                const now = performance.now();
                feedback = resized && now - previousTime < 250 ? feedback + 1 : 0;
                previousTime = now;
                width = page.innerWidth;
                height = page.innerHeight;
                if (feedback > 4) return;
                const style = page.getComputedStyle(body);
                const margins = parseFloat(style.marginTop) + parseFloat(style.marginBottom);
                update(Math.ceil(body.getBoundingClientRect().height + margins));
            }).observe(body);
        };
        observe(document.body, height => window.webkit.messageHandlers.previewHeight.postMessage(height));
        for (const frame of document.querySelectorAll('iframe.custom-iframe-container[data-entry]')) {
            frame.addEventListener('load', () => {
                const body = frame.contentDocument?.body;
                if (body) observe(body, height => frame.style.height = height + 'px');
            });
            frame.srcdoc = frame.dataset.entry;
        }
    })();
    """
}

// MARK: Document.Coordinator

extension Document {
    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        // MARK: Lifecycle

        init(height: Binding<CGFloat>) {
            _height = height
        }

        // MARK: Internal

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let number = message.body as? NSNumber else { return }
            let measured = CGFloat(number.doubleValue)
            guard measured.isFinite, measured > 0, measured != height else { return }
            height = measured
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> ()
        ) {
            let url = action.request.url?.absoluteString
            let local = url == "about:blank" || url == "about:srcdoc"
            decisionHandler(local && action.navigationType == .other ? .allow : .cancel)
        }

        // MARK: Private

        @Binding private var height: CGFloat
    }
}

// MARK: - PreviewWebView

private final class PreviewWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}
