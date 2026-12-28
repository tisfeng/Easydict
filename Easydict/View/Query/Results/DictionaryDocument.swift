//
//  DictionaryDocument.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import WebKit

/// A lazily created document for one dictionary row. Its lifetime is independent of table cell reuse.
@MainActor
final class DictionaryDocument: NSObject, WKNavigationDelegate {
    // MARK: Lifecycle

    override init() {
        let configuration = WKWebViewConfiguration()
        let messages = HeightMessages()
        configuration.userContentController.add(messages, name: "easydictHandler")
        self.view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        messages.document = self
    }

    // MARK: Internal

    let view: WKWebView
    private(set) var scrollHeight: CGFloat = 0
    var onHeight: ((CGFloat) -> ())?
    var onText: ((String) -> ())?
    var onLink: ((String) -> ())?
    var onFailure: (() -> ())?

    func render(_ html: String, width: CGFloat, needsText: Bool) {
        let scale = AppConfiguration.shared.fontSizeRatio
        let changed = content != html
        let needsStyle = changed || scale != fontScale || abs(view.frame.width - width) >= 0.5 || styleInvalid
        fontScale = scale
        styleInvalid = false
        extractText = needsText
        view.setFrameSize(NSSize(width: width, height: changed ? 0 : view.frame.height))
        if changed {
            reset()
            content = html
            navigation = view.loadHTMLString(html, baseURL: nil)
        } else if needsStyle, ready {
            updateStyle()
        }
    }

    func invalidateSize() {
        styleInvalid = true
    }

    func reset() {
        generation &+= 1
        content = nil
        navigation = nil
        scrollHeight = 0
        ready = false
        extracting = false
        view.stopLoading()
    }

    func discard() {
        reset()
        view.removeFromSuperview()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "easydictHandler")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation, navigation === self.navigation else { return }
        ready = true
        updateStyle()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(navigation)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failed(navigation)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> ()
    ) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        switch url.scheme?.lowercased() {
        case "x-dictionary":
            decisionHandler(.cancel)
            followDictionaryLink(url)
        // Scripts can create entry links after the original markup was rendered.
        case "entry", "mdict-entry":
            decisionHandler(.cancel)
            var target = String(url.absoluteString.dropFirst((url.scheme?.count ?? 0) + 1))
            if target.hasPrefix("//") { target.removeFirst(2) }
            if let hashIndex = target.firstIndex(of: "#") {
                target = String(target[..<hashIndex])
            }
            let word = (target.removingPercentEncoding ?? target).trim()
            if !word.isEmpty { onLink?(word) }
        default:
            decisionHandler(.allow)
        }
    }

    // MARK: Private

    private final class HeightMessages: NSObject, WKScriptMessageHandler {
        weak var document: DictionaryDocument?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.webView === document?.view, message.frameInfo.isMainFrame,
                  let data = message.body as? [String: Any],
                  data["method"] as? String == "noteToUpdateScrollHeight",
                  let generation = data["renderGeneration"] as? NSNumber,
                  let height = data["scrollHeight"] as? NSNumber else { return }
            document?.acceptHeight(CGFloat(height.doubleValue), generation: generation.uintValue)
        }
    }

    private var content: String?
    private var generation: UInt = 0
    private var navigation: WKNavigation?
    private var fontScale: CGFloat = 1
    private var ready = false
    private var styleInvalid = false
    private var extractText = false
    private var extracting = false

    private func failed(_ navigation: WKNavigation?) {
        guard let navigation, navigation === self.navigation else { return }
        reset()
        onFailure?()
    }

    private func updateStyle() {
        let script = """
        window.__easydictRenderGeneration = \(generation);
        if (typeof changeWebViewBodyFontSize === 'function') {
            changeWebViewBodyFontSize(\(fontScale));
            updateWebViewContentStyle();
            // An offscreen row has no animation frames yet. Report its initial size synchronously.
            if (typeof notifyContentHeight === 'function') notifyContentHeight();
        } else {
            changeIframeBodyFontSize(\(fontScale));
            updateAllIframeStyle();
        }
        """
        view.evaluateJavaScript(script) { [weak self, generation] _, error in
            guard let self, generation == self.generation, error != nil else { return }
            failed(navigation)
        }
    }

    private func acceptHeight(_ height: CGFloat, generation: UInt) {
        guard generation == self.generation, ready, height.isFinite, height > 0 else { return }
        if abs(scrollHeight - height) >= 0.5 {
            scrollHeight = height
            onHeight?(height)
        }
        guard extractText, !extracting, generation == self.generation else { return }
        extracting = true
        let script = """
        (() => {
            const frames = Array.from(document.querySelectorAll('iframe'));
            if (!frames.length) return document.body.innerText;
            return frames.map(frame => (frame.contentDocument?.body?.innerText || '') + '\\n\\n').join('');
        })();
        """
        view.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self, generation == self.generation else { return }
            extracting = false
            guard let text = result as? String, !text.trim().isEmpty else { return }
            extractText = false
            onText?(text)
        }
    }

    private func followDictionaryLink(_ url: URL) {
        let script = """
        for (const frame of document.querySelectorAll('iframe')) {
            for (const link of frame.contentDocument?.links || []) {
                if (link.getAttribute('href') === href || link.href === url) return link.innerText;
            }
        }
        return '';
        """
        let href = url.absoluteString
        let args = ["href": href.removingPercentEncoding ?? href, "url": href]
        let revision = generation
        view.callAsyncJavaScript(script, arguments: args, in: nil, in: .page) { [weak self] result in
            guard let self, revision == generation, case let .success(value) = result,
                  let text = value as? String, !text.trim().isEmpty else { return }
            onLink?(text.trim())
        }
    }
}
