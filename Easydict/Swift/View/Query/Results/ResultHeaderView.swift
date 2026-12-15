//
//  ResultHeaderView.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import SFSafeSymbols

/// The header stays visible when the body is collapsed or still loading.
final class ResultHeaderView: NSView {
    // MARK: Lifecycle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for view in [icon, name, model, error, loading, arrow, retry, stop] { addSubview(view) }
        name.isEditable = false
        name.isBordered = false
        name.backgroundColor = .clear
        name.maximumNumberOfLines = 1
        name.lineBreakMode = .byTruncatingTail
        name.cell?.truncatesLastVisibleLine = true
        name.alignment = .center
        name.font = .systemFont(ofSize: 13)
        model.clickBlock = { [weak self] _ in self?.showModels() }
        arrow.clickBlock = { [weak self] _ in self?.row?.toggle() }
        stop.clickBlock = { [weak self] _ in self?.row?.stop() }
        retry.clickBlock = { [weak self] _ in self?.row?.onRetry?() }
        stop.image = NSImage.querySymbol(.stopCircle)?.imageWithTintColor(.mm_color(withHexString: "#707070"))
        stop.toolTip = NSLocalizedString("stop", comment: "")
        retry.toolTip = NSLocalizedString("retry", comment: "")
        NotificationCenter.default.addObserver(
            self, selector: #selector(modelsChanged), name: .cliModelsDidChange, object: nil
        )
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { row?.toggle() }
    }

    override func mouseDown(with event: NSEvent) {}

    override func layout() {
        super.layout()
        guard row != nil else { return }
        let minimum = QueryWindowMetrics.shared.minimum.width
        let ratio = bounds.width / max(1, minimum - 20)
        icon.frame = NSRect(x: 8, y: 7, width: 16, height: 16)
        let size = name.intrinsicContentSize
        let titleWidth = min(size.width, 127 * ratio)
        name.frame = NSRect(x: 26, y: (bounds.height - size.height) / 2, width: titleWidth, height: size.height)
        let width = model.isHidden ? 0 : min(model.intrinsicContentSize.width, 120 * ratio)
        model.frame = NSRect(x: name.frame.maxX, y: 8, width: width, height: 14)
        error.frame = NSRect(x: model.frame.maxX + 5, y: 7, width: 16, height: 16)
        loading.frame = NSRect(x: model.frame.maxX + 3, y: 0, width: 52, height: bounds.height)
        arrow.frame = NSRect(x: bounds.width - 27, y: 4, width: 22, height: 22)
        retry.frame = arrow.frame.offsetBy(dx: -22, dy: 0)
        stop.frame = retry.frame
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func display(_ row: ResultRowState) {
        self.row = row
        let service = row.service
        icon.image = NSImage(named: service.iconName())
        name.attributedStringValue = NSAttributedString(
            string: service.name(),
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        name.toolTip = name.stringValue
        updateModel()
        updateStatus()
    }

    func updateStatus() {
        guard let row else { return }
        let result = row.result
        let streaming = row.service.isStream()
        let busy = result.isLoading || row.awaitingDictionary
        let kind = result.error?.type
        let warning = kind == .unsupportedLanguage || kind == .unsupportedQueryType || (kind == .noResult && !streaming)
        loading.startLoading(busy)
        error.isHidden = busy || result.isCombinedOCRFailure || result.hasTranslatedResult || !warning
        error.image = NSImage(named: result.isWarningErrorType ? "disabled" : "error")
        stop
            .isHidden =
            !(streaming && (result.isCombinedOCRInProgress || result.hasTranslatedResult && !result.isStreamFinished))
        retry.isHidden = !stop.isHidden || (!row.dictionaryFailed && (result.error == nil || result.isWarningErrorType))
        arrow.toolTip = row.isExpanded ? NSLocalizedString("hide", comment: "") : NSLocalizedString(
            "show",
            comment: ""
        )
        updateArrow()
    }

    // MARK: Private

    private struct ModelSelection {
        let service: StreamService
        let id: String
    }

    private weak var row: ResultRowState?
    private let icon = NSImageView()
    private let name = NSTextField(frame: .zero)
    private let model = ServiceModelButton(frame: .zero)
    private let error = NSImageView()
    private let loading = LoadingDotsView(frame: .zero)
    private let arrow = QueryButton(frame: .zero)
    private var arrowAppearance: (asset: String, dark: Bool)?
    private let stop = QueryButton(frame: .zero)
    private let retry = QueryButton(frame: .zero)

    private func updateColors() {
        layer?.backgroundColor = (isDarkMode ? NSColor.ez_titleBarBgDark() : NSColor.ez_titleBarBgLight()).cgColor
        name.textColor = isDarkMode ? .ez_resultTextDark() : .ez_resultTextLight()
        retry.image = NSImage.querySymbol(.arrowClockwiseCircle)?
            .imageWithTintColor(isDarkMode ? .ez_imageTintDark() : .ez_imageTintLight())
        updateArrow()
    }

    private func updateArrow() {
        let asset = row?.isExpanded == true ? "arrow-down" : "arrow-left"
        let dark = isDarkMode
        if let previous = arrowAppearance, previous.asset == asset, previous.dark == dark { return }
        arrowAppearance = (asset, dark)
        arrow.image = NSImage(named: asset)?.queryImage(size: NSSize(width: 22, height: 22))
            .imageWithTintColor(dark ? .ez_imageTintDark() : .ez_imageTintLight())
    }

    @objc
    private func modelsChanged(_ notification: Notification) {
        guard let service = row?.service as? CLIService else { return }
        if let type = notification.userInfo?[UserInfoKey.serviceType] as? String,
           type != service.serviceType().rawValue { return }
        updateModel()
    }

    private func updateModel() {
        needsLayout = true
        let service = row?.service as? StreamService
        model.isHidden = service == nil
        model.title = service?.modelDisplayName ?? ""
        model.toolTip = service.map { $0.modelSelectionTitle(for: $0.model) }
    }

    private func showModels() {
        guard let service = row?.service as? StreamService else { return }
        let menu = NSMenu()
        for id in service.selectableModels {
            let item = menu.addItem(
                withTitle: service.modelSelectionTitle(for: id),
                action: #selector(selectModel),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = ModelSelection(service: service, id: id)
            item.state = id == service.model ? .on : .off
            item.toolTip = id.isEmpty ? item.title : id
        }
        if let hint = service.modelSelectionHint, !hint.isEmpty {
            menu.addItem(.separator())
            menu.addItem(withTitle: hint, action: nil, keyEquivalent: "")
        }
        menu.popUp(belowView: model)
    }

    @objc
    private func selectModel(_ item: NSMenuItem) {
        guard let selection = item.representedObject as? ModelSelection,
              row?.service === selection.service else { return }
        selection.service.selectModel(selection.id)
        updateModel()
    }
}
