//
//  QueryTable.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

// MARK: - QueryTable

/// Owns the table's row mapping, visible controls and measurements for one window.
final class QueryTable: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    // MARK: Lifecycle

    init(frame: CGRect, windowType: QueryWindowType) {
        self.windowType = windowType
        let cell = NSRect(x: 0, y: 0, width: frame.width - 20, height: frame.height)
        self.input = QueryInputView(frame: cell)
        self.language = LanguageBarView(frame: cell)
        super.init(frame: frame)
        input.windowType = windowType
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        hasVerticalScroller = true
        verticalScroller?.controlSize = .small
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6.5, right: 0)
        table.frame = bounds
        table.wantsLayer = true
        table.layer?.drawsAsynchronously = true
        table.style = .plain
        let column = NSTableColumn(identifier: .init("query"))
        column.resizingMask = [.userResizingMask, .autoresizingMask]
        table.addTableColumn(column)
        table.delegate = self
        table.dataSource = self
        table.refusesFirstResponder = true
        table.rowHeight = 40
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.intercellSpacing = CGSize(width: 20, height: 7)
        table.gridColor = .clear
        documentView = table
        table.sizeLastColumnToFit()
        updateBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    private(set) var sideBySide = false
    let input: QueryInputView
    let language: LanguageBarView
    var onResize: ((ResultGrowth) -> ())?

    private(set) var measuredWidth: CGFloat = 0

    var measuredHeight: CGFloat {
        entries.reduce(0) { $0 + height(of: $1) + table.intercellSpacing.height }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func reload(_ rows: [ResultRowState], model: QueryModel) {
        let config = AppConfiguration.shared
        let useColumns = config.usesSideBySideLayout(windowType: windowType)
        if sideBySide && !useColumns {
            input.removeFromSuperview()
            language.removeFromSuperview()
        }
        sideBySide = useColumns
        updateBackground()
        entries = []
        if !sideBySide, config.showInputTextField(key: .inputFieldCellVisible, windowType: windowType) {
            entries.append(.input)
        }
        if !sideBySide, config.showInputTextField(key: .selectLanguageCellVisible, windowType: windowType) {
            entries.append(.language)
        }
        entries += rows.map(Entry.result)
        let active = Set(rows.map(ObjectIdentifier.init))
        cards = cards.filter { active.contains($0.key) }
        input.placeholderText = QueryUsageStore.shared.queryCount > 100 ? "" : NSLocalizedString(
            "query.input.placeholder",
            comment: ""
        )
        input.queryModel = model
        language.queryModel = model
        inputHeight = input.heightOfQueryView
        table.reloadData()
        remeasure()
    }

    func remeasure() {
        measuredWidth = contentSize.width
        table.sizeLastColumnToFit()
        let hidden = window?.isVisible != true
        for case let .result(row) in entries {
            row.invalidateDocumentSize()
            if hidden, row.usesDictionary, row.document == nil { continue }
            if row.isExpanded || cards[ObjectIdentifier(row)] != nil {
                _ = card(for: row)
            }
        }
        if hasInput {
            input.frame.size.width = cellWidth
            inputHeight = input.heightOfQueryView
        }
        updateHeights()
        onResize?(.none)
    }

    func updateInput(height: CGFloat, growth: ResultGrowth) {
        guard hasInput, height != inputHeight else { return }
        inputHeight = height
        let grew = updateHeights(IndexSet(integer: 0))
        onResize?(grew ? growth : .none)
    }

    func refresh(_ row: ResultRowState, growth: ResultGrowth) {
        guard let index = entries.firstIndex(where: { entry in
            if case let .result(state) = entry { return row === state }
            return false
        }) else { return }
        if row.isExpanded || cards[ObjectIdentifier(row)] != nil {
            _ = card(for: row)
        }
        let grew = updateHeights(IndexSet(integer: index))
        onResize?(grew ? growth : .none)
    }

    @discardableResult
    func updateHeights(_ indexes: IndexSet? = nil) -> Bool {
        guard !updating else { return false }
        updating = true
        defer { updating = false }
        var changes = IndexSet()
        var grew = false
        for index in indexes ?? IndexSet(entries.indices) where index < table.numberOfRows {
            let desired = height(of: entries[index]) + table.intercellSpacing.height
            let delta = desired - table.rect(ofRow: index).height
            if abs(delta) >= 0.5 {
                changes.insert(index)
                grew = grew || delta > 0
            }
        }
        if !changes.isEmpty {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: changes)
            }
        }
        return grew
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch entries[row] {
        case .input: input
        case .language: language
        case let .result(state): card(for: state)
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        height(of: entries[row])
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    // MARK: Private

    private enum Entry {
        case input
        case language
        case result(ResultRowState)
    }

    private let windowType: QueryWindowType
    private let table = QueryTableView(frame: .zero)
    private var entries: [Entry] = []
    private var cards: [ObjectIdentifier: ResultCardView] = [:]
    private var updating = false
    private var inputHeight: CGFloat = 0

    private var hasInput: Bool {
        if case .input = entries.first { return true }
        return false
    }

    private var cellWidth: CGFloat { max(1, contentSize.width - table.intercellSpacing.width) }

    private func height(of entry: Entry) -> CGFloat {
        switch entry {
        case .input:
            let minimum = QueryWindowMetrics.shared.inputViewMinHeight(windowType) + QueryInputView.toolbarHeight
            return inputHeight.isFinite ? max(inputHeight, minimum) : minimum
        case .language: return 35
        case let .result(row):
            let height = row.isExpanded ? max(row.height, ResultCardView.headerHeight) : ResultCardView.headerHeight
            if sideBySide, entries.count == 1 {
                return max(height, bounds.height - contentInsets.bottom - table.intercellSpacing.height)
            }
            return height
        }
    }

    private func card(for row: ResultRowState) -> ResultCardView {
        let key = ObjectIdentifier(row)
        let view = cards[key] ?? ResultCardView(frame: .zero)
        cards[key] = view
        view.frame.size.width = cellWidth
        view.display(row, serviceBarBelow: sideBySide)
        return view
    }

    private func updateBackground() {
        backgroundColor = queryColors.window
        drawsBackground = !sideBySide
        table.backgroundColor = sideBySide ? .clear : backgroundColor
    }
}

// MARK: - QueryColumns

/// The same controls move from table rows into the fixed left column and language bar.
final class QueryColumns: NSView {
    // MARK: Lifecycle

    init(table: QueryTable) {
        self.table = table
        super.init(frame: table.frame)
        autoresizesSubviews = false
        field.wantsLayer = true
        field.layer?.cornerRadius = 8
        addSubview(table)
        arrange()
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollerChanged), name: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Internal

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        field.layer?.backgroundColor = queryColors.result.cgColor
    }

    override func layout() {
        super.layout()
        if table.sideBySide {
            let gutter = table.scrollerStyle == .legacy
                ? NSScroller
                .scrollerWidth(for: table.verticalScroller?.controlSize ?? .small, scrollerStyle: .legacy) : 0
            let width = max(0, (bounds.width - 30 - gutter) / 2)
            let height = max(0, bounds.height - 55.5)
            table.language.frame = NSRect(x: 10, y: bounds.height - 38.5, width: width * 2 + 10, height: 35)
            table.input.frame = NSRect(x: 10, y: 10, width: width, height: height)
            field.frame = NSRect(x: width + 20, y: 10, width: width, height: height)
            table.frame = NSRect(x: width + 10, y: 0, width: width + 20 + gutter, height: height + 13.5)
            table.layoutSubtreeIfNeeded()
            updateMask()
        } else {
            table.frame = bounds
        }
        if abs(table.measuredWidth - table.contentSize.width) >= 0.5 {
            table.remeasure()
        } else if table.sideBySide {
            table.updateHeights()
        }
    }

    func arrange() {
        if table.sideBySide {
            addSubview(table.input)
            addSubview(table.language)
            addSubview(field, positioned: .below, relativeTo: table)
            field.layer?.backgroundColor = queryColors.result.cgColor
        } else {
            field.removeFromSuperview()
            table.layer?.mask = nil
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    // MARK: Private

    private let table: QueryTable
    private let field = NSView(frame: .zero)

    @objc
    private func scrollerChanged() {
        needsLayout = true
    }

    private func updateMask() {
        let rect = table.convert(field.frame, from: self)
        let path = CGMutablePath()
        path.addRoundedRect(in: rect, cornerWidth: 8, cornerHeight: 8)
        if let scroller = table.verticalScroller {
            let strip = scroller.frame
            let x = max(rect.maxX, strip.minX)
            path.addRect(CGRect(x: x, y: strip.minY, width: max(0, strip.maxX - x), height: strip.height))
        }
        let mask = CAShapeLayer()
        mask.frame = table.bounds
        mask.path = path
        table.layer?.mask = mask
    }
}
