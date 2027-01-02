//
//  QueryTable.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit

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

    let input: QueryInputView
    let language: LanguageBarView
    var onResize: ((ResultGrowth) -> ())?

    var measuredHeight: CGFloat {
        entries.reduce(0) { $0 + height(of: $1) + table.intercellSpacing.height }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func reload(_ rows: [ResultRowState], model: QueryModel) {
        let config = AppConfiguration.shared
        entries = []
        if config.showInputTextField(key: .inputFieldCellVisible, windowType: windowType) {
            entries.append(.input)
        }
        if config.showInputTextField(key: .selectLanguageCellVisible, windowType: windowType) {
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
            if input.isCollapsed { return QueryInputView.toolbarHeight }
            let minimum = QueryWindowMetrics.shared.inputViewMinHeight(windowType) + QueryInputView.toolbarHeight
            return inputHeight.isFinite ? max(inputHeight, minimum) : minimum
        case .language: return 35
        case let .result(row):
            return row.isExpanded ? max(row.height, ResultCardView.headerHeight) : ResultCardView.headerHeight
        }
    }

    private func card(for row: ResultRowState) -> ResultCardView {
        let key = ObjectIdentifier(row)
        let view = cards[key] ?? ResultCardView(frame: .zero)
        cards[key] = view
        view.frame.size.width = cellWidth
        view.display(row)
        return view
    }

    private func updateBackground() {
        backgroundColor = queryColors.window
        table.backgroundColor = backgroundColor
    }
}
