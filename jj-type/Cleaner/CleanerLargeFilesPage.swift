//
//  CleanerLargeFilesPage.swift
//  jj-type
//
//  大文件: scans the home directory for files above a size threshold, sorted
//  largest first. Every row can be inspected (where it lives, what it is, AI
//  advice) and revealed in Finder; the only destructive action is "move to
//  the Trash", which stays reversible.
//

import AppKit

@MainActor
final class CleanerLargeFilesPage: CleanerBasePage {

    private     /// User-selectable size floor. The toolbar popup lists every entry; the
    /// default is 50 MB.
    static let thresholds: [(title: String, bytes: Int64)] = [
        ("10 MB", 10 * 1024 * 1024),
        ("50 MB", 50 * 1024 * 1024),
        ("100 MB", 100 * 1024 * 1024),
        ("500 MB", 500 * 1024 * 1024),
        ("1 GB", 1024 * 1024 * 1024),
        ("5 GB", 5 * 1024 * 1024 * 1024),
    ]

    private var items: [CleanItem] = []
    private var visibleItems: [CleanItem] = []
    private var selectedIDs = Set<UUID>()
    /// Index into `thresholds` (1 = 50 MB, the default floor).
    private var thresholdIndex = 1
    private var oldOnly = false
    private var truncated = false

    private let thresholdPopup = NSPopUpButton()
    private let oldOnlyToggle = NSButton(checkboxWithTitle: "仅显示 6 个月未访问",
                                         target: nil, action: nil)
    private let card = CleanerFileCard()
    private let summaryLabel = NSTextField(labelWithString: "")
    /// Kept so the scan placeholder can be swapped back to the real chrome.
    private var toolbarCard: CardView?
    /// `setBody` removes the header with everything else — keep a reference
    /// or the title vanished after the first scan.
    private var headerView: NSView?
    private var didBuild = false

    override func pageDidAppear() {
        guard !didBuild else { return }
        buildPage()
        // NO auto-scan: walking the whole home directory is the single most
        // expensive operation in the app, so it waits for an explicit click.
        showIdleState()
    }

    /// Pre-scan state: toolbar visible, list empty, footer offers 开始扫描.
    private func showIdleState() {
        summaryLabel.stringValue = "—"
        visibleItems = []
        card.reload([], selected: [], emptyMessage: "点击「开始扫描」查找大文件")
        setFooter(mode: .idle,
                  label: "扫描主目录中大于 \(Self.thresholds[thresholdIndex].title) 的文件",
                  primaryTitle: "开始扫描",
                  action: { [weak self] in self?.startScan() })
    }

    /// The scan runs INSIDE this page's own chrome (the toolbar must stay
    /// usable so the threshold can be changed mid-flight).
    override var providesOwnScanningUI: Bool { true }
    override func startScanAgain() {
        startScan()
    }

    /// The scanning placeholder replaces the whole body; put the toolbar and
    /// the file list back as soon as the scan ends or is cancelled.
    override func finishScan() {
        _ = restoreAfterScan()
    }

    @discardableResult
    override func restoreAfterScan() -> Bool {
        guard let toolbarCard else { return false }
        setBody([headerView, toolbarCard, card].compactMap { $0 })
        // Cancel also lands here — the summary must stop claiming a scan is
        // running (it stayed on "正在扫描…" forever before).
        if items.isEmpty {
            summaryLabel.stringValue = "—"
            card.reload([], selected: [], emptyMessage: "点击「重新扫描」开始查找")
        } else {
            applyFilter()
        }
        return true
    }


    // MARK: - Layout

    private func buildPage() {
        // Idempotent: 重新扫描 can be reached from the 已取消 card, which
        // means the chrome must be rebuilt exactly once.
        guard !didBuild else { return }
        didBuild = true
        headerView = addHeader("大文件", "找出主目录下占空间最多的文件。点击任意一行可以查看它在哪里、"
                               + "是什么，必要时用 AI 判断能否清理。")

        let toolbar = Theme.card()
        thresholdPopup.removeAllItems()
        for title in Self.thresholds.map(\.title) {
            thresholdPopup.addItem(withTitle: title)
        }
        thresholdPopup.selectItem(at: thresholdIndex)
        thresholdPopup.target = self
        thresholdPopup.action = #selector(thresholdChanged)

        let sizeLabel = NSTextField(labelWithString: "大于")
        sizeLabel.font = Theme.body()

        oldOnlyToggle.state = oldOnly ? .on : .off
        oldOnlyToggle.font = Theme.body()
        oldOnlyToggle.target = self
        oldOnlyToggle.action = #selector(oldOnlyChanged)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        summaryLabel.font = Theme.caption()
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.alignment = .right
        summaryLabel.stringValue = "正在扫描…"

        let row = NSStackView(views: [sizeLabel, thresholdPopup, oldOnlyToggle, spacer, summaryLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2)
            .isActive = true
        toolbar.content.addArrangedSubview(row)
        toolbarCard = toolbar
        addBodyView(toolbar)

        card.onInspectItem = { [weak self] item in
            self?.inspectItem(item)
        }
        card.onSelectionChanged = { [weak self] ids in
            self?.selectedIDs = ids
            self?.updateFooter()
        }
        addBodyView(card)
        pinWidth(card, height: 360)
        // Leave room for the detail panel: without it the list's last row
        // lived exactly where the panel expands.
        bodyStack.setCustomSpacing(0, after: card)
    }

    // MARK: - Scan

    @objc func startScan() {
        // The 已取消 placeholder replaces the whole body, so 重新扫描 has to
        // put the toolbar + list back before the new walk reports anything.
        buildPage()
        _ = restoreAfterScan()
        resetInspect()
        summaryLabel.stringValue = "正在扫描…"
        card.reload([], selected: [], emptyMessage: "正在扫描…")
        let minSize = Self.thresholds[thresholdIndex].bytes
        runScan(title: "正在扫描大文件…") { progress in
            .largeFiles(CleanerScanner.scanLargeFiles(minSize: minSize,
                                                      olderThan: nil,
                                                      progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .largeFiles(result) = output else { return }
            self.items = result.items
            self.truncated = result.truncated
            self.selectedIDs.removeAll()
            self.applyFilter()
            self.updateFooter()
        }
    }

    private func applyFilter() {
        if oldOnly {
            let cutoff = Date().addingTimeInterval(-180 * 24 * 60 * 60)
            visibleItems = items.filter { item in
                guard let access = item.lastAccess else { return true }
                return access < cutoff
            }
        } else {
            visibleItems = items
        }
        let bytes = visibleItems.reduce(Int64(0)) { $0 + $1.byteSize }
        var summary = "\(visibleItems.count) 个文件 · \(CleanerFormat.size(bytes))"
        if truncated {
            summary += " · 仅显示最大的 1000 个"
        }
        summaryLabel.stringValue = summary
        card.reload(visibleItems,
                    selected: selectedIDs,
                    emptyMessage: "没有找到超过 \(Self.thresholds[thresholdIndex].title) 的文件")
    }

    // MARK: - Actions

    @objc private func thresholdChanged() {
        thresholdIndex = max(0, thresholdPopup.indexOfSelectedItem)
        items = []
        selectedIDs.removeAll()
        card.reload([], selected: [], emptyMessage: "正在扫描…")
        startScan()
    }

    @objc private func oldOnlyChanged() {
        oldOnly = oldOnlyToggle.state == .on
        selectedIDs = selectedIDs.intersection(Set(visibleItems.map(\.id)))
        applyFilter()
        updateFooter()
    }

    private var selectedItems: [CleanItem] {
        visibleItems.filter { selectedIDs.contains($0.id) }
    }

    private func inspectItem(_ item: CleanItem) {
        inspect(item: item) { [weak self] (id: UUID, advice: CleanerAdviceInfo) in
            // A "建议保留" file is unchecked so it can never go out by accident.
            guard advice.level == .keep else { return }
            self?.selectedIDs.remove(id)
            self?.card.updateSelection(self?.selectedIDs ?? [])
            self?.updateFooter()
        }
    }

    private func updateFooter() {
        let selected = selectedItems
        let bytes = selected.reduce(Int64(0)) { $0 + $1.byteSize }
        setFooter(mode: .idle,
                  label: selected.isEmpty
                    ? "勾选要清理的文件，或点击一行查看详情"
                    : "已选 \(CleanerFormat.count(selected.count)) · \(CleanerFormat.size(bytes))",
                  primaryTitle: "移到废纸篓",
                  primaryEnabled: !selected.isEmpty,
                  action: selected.isEmpty ? nil : { [weak self] in self?.trashSelected() })
    }

    private func trashSelected() {
        let selected = selectedItems
        guard !selected.isEmpty else { return }
        guard confirm(title: "将 \(selected.count) 个文件移到废纸篓？", items: selected) else {
            return
        }
        runDelete(title: "正在移到废纸篓…") { progress in
            CleanerService.delete(items: selected, progress: progress)
        } complete: { [weak self] result in
            guard let self else { return }
            let removed = Set(selected.map(\.id))
            self.items.removeAll { removed.contains($0.id) }
            self.selectedIDs.subtract(removed)
            self.resetInspect()
            self.applyFilter()
            self.updateFooter()
            if !result.failures.isEmpty {
                let first = result.failures[0]
                self.toast("\(result.failures.count) 个文件未能移动：\(first.reason)",
                           symbol: "exclamationmark.triangle.fill")
            } else {
                self.toast("已移到废纸篓 \(CleanerFormat.size(result.trashedBytes))")
            }
        }
    }
}

// MARK: - File list card

/// Scrollable, checkable file list inside a rounded card. Rows show the Finder
/// icon, the name, why the file probably exists, the size and the last access
/// date; a click anywhere but the checkbox opens the detail panel.
final class CleanerFileCard: NSView {

    /// Checkbox mode or plain selection mode (the app list: a single choice,
    /// no checkboxes).
    enum Style {
        case checkboxes
        case selection
    }

    var onInspectItem: ((CleanItem) -> Void)?
    var onSelectionChanged: ((Set<UUID>) -> Void)?
    var style: Style = .checkboxes { didSet { tableView.reloadData() } }

    private let tableView = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private var items: [CleanItem] = []
    private var selectedIDs = Set<UUID>()
    private var isSyncing = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = Theme.cornerRadius
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("largeFile"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 44
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.gridStyleMask = []

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = Theme.body()
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scroll)
        addSubview(emptyLabel)
        let inset: CGFloat = 6
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyLabel.widthAnchor.constraint(equalTo: widthAnchor, constant: -60),
        ])
    }

    // MARK: Data

    func reload(_ items: [CleanItem],
                selected: Set<UUID>,
                emptyMessage: String) {
        self.items = items
        self.selectedIDs = selected
        emptyLabel.stringValue = emptyMessage
        emptyLabel.isHidden = !items.isEmpty
        scroll.isHidden = items.isEmpty
        tableView.reloadData()
    }

    func updateSelection(_ selected: Set<UUID>) {
        selectedIDs = selected
        isSyncing = true
        applySelectionToVisibleRows()
        isSyncing = false
    }

    /// Scrolls the row for `id` into view INSIDE this table and returns its
    /// rect in the card's own coordinates, so the caller can also bring the
    /// card into the page viewport. `nil` when the id is not in this card.
    func reveal(id: UUID) -> NSRect? {
        guard let row = items.firstIndex(where: { $0.id == id }) else { return nil }
        tableView.scrollRowToVisible(row)
        // The card has a FIXED height and lives inside the page's scroll view:
        // scrolling only the table left the whole card half below the detail
        // panel (the "遮住 last item" report on 大文件). Return the row rect in
        // the CARD's coordinates so the page can scroll the card into view.
        // `rect(ofRow:)` is already in the TABLE's coordinate system, which
        // IS the clip view's coordinate system (its bounds.origin is just the
        // scroll offset). Subtracting that offset again shifted the rect up by
        // the scroll position, so the page scrolled to the wrong place and the
        // last row stayed under the detail panel.
        let rowRect = tableView.rect(ofRow: row)
        return convert(rowRect, from: tableView)
    }

    /// Re-colours the rows that are on screen instead of `reloadData()`,
    /// which re-creates cells mid-click and throws away the scroll position.
    private func applySelectionToVisibleRows() {
        for row in 0..<items.count {
            guard let cell = tableView.view(atColumn: 0, row: row,
                                            makeIfNecessary: false) as? CleanerFileRowView
            else { continue }
            cell.setSelected(selectedIDs.contains(items[row].id))
        }
    }
}

// MARK: - Table data source

extension CleanerFileCard: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let item = items[row]
        let cell = (tableView.makeView(withIdentifier: CleanerFileRowView.reuseIdentifier,
                                       owner: self) as? CleanerFileRowView) ?? CleanerFileRowView()
        let isSelected = selectedIDs.contains(item.id)
        cell.configure(item: item, isSelected: isSelected, showsCheckbox: style == .checkboxes)
        cell.onToggle = { [weak self] isOn in
            guard let self, !self.isSyncing else { return }
            if isOn { self.selectedIDs.insert(item.id) } else { self.selectedIDs.remove(item.id) }
            self.onSelectionChanged?(self.selectedIDs)
        }
        cell.onInspect = { [weak self] in
            guard let self else { return }
            if self.style == .selection {
                self.selectedIDs = [item.id]
                self.applySelectionToVisibleRows()
                self.onSelectionChanged?(self.selectedIDs)
            }
            self.onInspectItem?(item)
        }
        return cell
    }

    func tableView(_ tableView: NSTableView,
                   menuForEvent event: NSEvent,
                   row: Int) -> NSMenu? {
        guard row >= 0, row < items.count else { return nil }
        let item = items[row]
        let menu = NSMenu()
        menu.autoenablesItems = false

        let details = NSMenuItem(title: "查看详情", action: #selector(inspectMenuRow(_:)),
                                 keyEquivalent: "")
        details.target = self
        details.representedObject = row
        menu.addItem(details)

        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealMenuRow(_:)),
                                keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = item.url
        menu.addItem(reveal)

        return menu
    }

    @objc private func inspectMenuRow(_ sender: NSMenuItem) {
        guard let row = sender.representedObject as? Int, row < items.count else { return }
        onInspectItem?(items[row])
    }

    @objc private func revealMenuRow(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

// MARK: - Row

/// One file row: checkbox · Finder icon · name + why-it-exists · size · date.
final class CleanerFileRowView: NSTableCellView {

    static let reuseIdentifier = NSUserInterfaceItemIdentifier("cleanerFileRow")

    var onToggle: ((Bool) -> Void)?
    var onInspect: (() -> Void)?

    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private var showsCheckbox = true
    private var isSelectedRow = false
    /// Identity of the row currently rendered — used to scroll it into view.
    private(set) var itemID: UUID?
    /// App rows show a bigger Finder icon (the uninstaller's whole point);
    /// file rows stay at 20 pt so the list stays dense.
    private var iconSide: CGFloat = 20
    private var iconWidth: NSLayoutConstraint?
    private var iconHeight: NSLayoutConstraint?
    /// The checkbox is hidden in app-list mode; collapsing its width removes
    /// the empty gutter a hidden NSButton would still occupy.
    private var checkboxWidth: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        wantsLayer = true

        checkbox.target = self
        checkbox.action = #selector(toggle)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = Theme.bodyMedium()
        nameLabel.lineBreakMode = .byTruncatingMiddle
        hintLabel.font = Theme.caption()
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail

        sizeLabel.font = Theme.bodyMedium()
        sizeLabel.alignment = .right
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)
        dateLabel.font = Theme.caption()
        dateLabel.textColor = .tertiaryLabelColor
        dateLabel.alignment = .right
        dateLabel.setContentHuggingPriority(.required, for: .horizontal)

        let nameStack = NSStackView(views: [nameLabel, hintLabel])
        nameStack.orientation = .vertical
        nameStack.alignment = .leading
        nameStack.spacing = 1
        nameStack.translatesAutoresizingMaskIntoConstraints = false
        nameStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let dateStack = NSStackView(views: [sizeLabel, dateLabel])
        dateStack.orientation = .vertical
        dateStack.alignment = .trailing
        dateStack.spacing = 1
        dateStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(checkbox)
        addSubview(iconView)
        addSubview(nameStack)
        addSubview(dateStack)
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),

            nameStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 9),
            nameStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameStack.trailingAnchor.constraint(lessThanOrEqualTo: dateStack.leadingAnchor,
                                                constant: -10),

            dateStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            dateStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        let boxWidth = checkbox.widthAnchor.constraint(equalToConstant: 18)
        boxWidth.isActive = true
        checkboxWidth = boxWidth

        let width = iconView.widthAnchor.constraint(equalToConstant: 20)
        let height = iconView.heightAnchor.constraint(equalToConstant: 20)
        width.isActive = true
        height.isActive = true
        iconWidth = width
        iconHeight = height

    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Highlights/un-highlights this row without touching its content.
    func setSelected(_ selected: Bool) {
        guard isSelectedRow != selected else { return }
        isSelectedRow = selected
        needsDisplay = true
    }

    func configure(item: CleanItem, isSelected: Bool, showsCheckbox: Bool = true) {
        self.itemID = item.id
        self.showsCheckbox = showsCheckbox
        isSelectedRow = isSelected
        checkbox.isHidden = !showsCheckbox
        checkboxWidth?.constant = showsCheckbox ? 18 : 0
        checkbox.state = isSelected ? .on : .off
        checkbox.setAccessibilityLabel(item.displayName)
        let side: CGFloat = showsCheckbox ? 20 : 28
        if iconSide != side {
            iconSide = side
            iconWidth?.constant = side
            iconHeight?.constant = side
        }
        iconView.image = CleanerIcons.image(for: item.url, kind: item.kind, side: side)
        nameLabel.stringValue = item.displayName
        // App rows (no checkbox) show version / size / bundle id in `detail`
        // plus the related-file count; file rows show the file's own path.
        hintLabel.stringValue = showsCheckbox
            ? (item.hint ?? CleanerFormat.path(item.url.deletingLastPathComponent()))
            : [item.detail, item.hint].compactMap { $0 }.joined(separator: " · ")
        hintLabel.isHidden = hintLabel.stringValue.isEmpty
        sizeLabel.stringValue = CleanerFormat.size(item.byteSize)
        // An app bundle has no "last used" date — showing 未知 there looked
        // like a broken column, so app rows simply omit it.
        dateLabel.stringValue = showsCheckbox
            ? CleanerFormat.relative(item.lastAccess).replacingOccurrences(of: "前", with: "")
            : ""
        dateLabel.isHidden = dateLabel.stringValue.isEmpty
        toolTip = CleanerFormat.path(item.url)
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 6
        // Only a real selection paints a background — a hover tint made a
        // two-finger scroll look like it was selecting rows.
        layer?.backgroundColor = (!showsCheckbox && isSelectedRow)
            ? Theme.accent.withAlphaComponent(0.16).cgColor : nil
    }

    @objc private func toggle() {
        onToggle?(checkbox.state == .on)
    }

    override func mouseDown(with event: NSEvent) {
        onInspect?()
    }

    /// A click anywhere in the row must reach `mouseDown` — labels and image
    /// views are hit-tested first and would otherwise swallow it, leaving the
    /// detail panel unreachable except on empty pixels.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if !checkbox.isHidden, hit === checkbox || hit.isDescendant(of: checkbox) {
            return hit
        }
        return self
    }

}
