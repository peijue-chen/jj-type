//
//  CleanerDuplicatesPage.swift
//  jj-type
//
//  重复文件: scans the home directory for files whose FULL content is
//  byte-identical (size → 64 KB prefix → SHA-256) and lists them as grouped
//  cards. Every group keeps at least one copy unchecked by default (the
//  oldest modification date is recommended), and the only destructive action
//  is moving the extra copies to the Trash.
//

import AppKit

@MainActor
final class CleanerDuplicatesPage: CleanerBasePage {

    private static let thresholds: [(title: String, bytes: Int64)] = [
        ("512 KB", 512 * 1024),
        ("1 MB", 1024 * 1024),
        ("5 MB", 5 * 1024 * 1024),
        ("10 MB", 10 * 1024 * 1024),
        ("50 MB", 50 * 1024 * 1024),
    ]
    private static let defaultThresholdIndex = 1
    private static let initiallyExpandedCards = 2

    private var groups: [DuplicateGroup] = []
    private var cards: [CleanerDuplicateGroupCard] = []
    private var totalGroups = 0
    private var totalReclaimable: Int64 = 0
    private var truncated = false
    private var thresholdIndex = defaultThresholdIndex
    private var isScanning = false
    private var isDeleting = false
    private var didBuild = false

    private var headerView: NSView?
    private var toolbarCard: CardView?
    private let thresholdPopup = NSPopUpButton()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let keepOneButton = Theme.button("每组只保留一份", symbol: "checkmark.circle")

    // MARK: - Lifecycle

    override func pageDidAppear() {
        guard !didBuild else { return }
        buildPage()
        showIdleState()
    }

    override func pageWillDisappear() {
        let wasBusy = isScanning || isDeleting
        super.pageWillDisappear()
        guard wasBusy else { return }
        // Closing the window cancels the worker; without this the restored
        // page showed a frozen "正在扫描…" state.
        _ = restoreAfterScan()
        setFooter(mode: .idle,
                  label: "已取消扫描",
                  primaryTitle: "重新扫描",
                  action: { [weak self] in self?.startScan() })
    }

    /// The toolbar stays visible during a scan so its threshold popup can be
    /// changed mid-flight (same pattern as 大文件).
    override var providesOwnScanningUI: Bool { true }
    override func startScanAgain() { startScan() }

    // MARK: - Layout

    private func buildPage() {
        guard !didBuild else { return }
        didBuild = true
        headerView = addHeader(
            "重复文件",
            "按文件大小与完整内容（SHA-256）比对，找出完全相同的多个副本。"
                + "默认每组保留最早修改的一份、勾选其余副本，每组至少保留一份；删除会移到废纸篓。"
                + "点击任意副本可以查看详情。")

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

        summaryLabel.font = Theme.caption()
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.alignment = .right
        summaryLabel.stringValue = "—"
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let inner = contentWidth - Theme.cardPadding * 2
        let topRow = NSStackView(views: [sizeLabel, thresholdPopup, spacer, summaryLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 10
        topRow.widthAnchor.constraint(equalToConstant: inner).isActive = true

        keepOneButton.target = self
        keepOneButton.action = #selector(resetKeepOne)
        keepOneButton.toolTip = "每组只保留最早修改的一份，其余副本重新勾选"
        keepOneButton.isEnabled = false

        let hint = Theme.hint("默认每组保留最早修改的一份、勾选其余副本，也可以手动改选保留哪一份。")
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bottomRow = NSStackView(views: [keepOneButton, hint])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 10
        bottomRow.widthAnchor.constraint(equalToConstant: inner).isActive = true

        toolbar.content.addArrangedSubview(topRow)
        toolbar.content.addArrangedSubview(bottomRow)
        toolbarCard = toolbar
        addBodyView(toolbar)
    }

    private var baseViews: [NSView] {
        [headerView, toolbarCard].compactMap { $0 }
    }

    /// Rebuilds header + toolbar + the supplied footer cards. `setBody` wipes
    /// every arranged subview, so the header and toolbar must be re-supplied
    /// on every body change.
    private func renderBody(_ extra: [NSView]) {
        setBody(baseViews + extra)
        if let headerView { bodyStack.setCustomSpacing(18, after: headerView) }
    }

    private func makeStatusCard(_ message: String) -> NSView {
        let card = Theme.card()
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = Theme.body()
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 4
        label.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2)
            .isActive = true
        card.content.addArrangedSubview(label)
        return card
    }

    private func showIdleState() {
        summaryLabel.stringValue = "—"
        keepOneButton.isEnabled = false
        renderBody([makeStatusCard(
            "点击「开始扫描」按内容查找重复文件。\n"
                + "扫描会跳过 ~/Library、隐藏目录、应用包以及 node_modules 等依赖目录，"
                + "只比较大于所选大小的普通文件。")])
        setFooter(mode: .idle,
                  label: "扫描主目录中大于 \(Self.thresholds[thresholdIndex].title) 的文件，按内容查找重复",
                  primaryTitle: "开始扫描",
                  action: { [weak self] in self?.startScan() })
    }

    // MARK: - Scan

    @objc func startScan() {
        buildPage()
        resetInspect()
        groups = []
        cards = []
        totalGroups = 0
        totalReclaimable = 0
        truncated = false
        isScanning = true
        isDeleting = false
        thresholdPopup.isEnabled = true
        summaryLabel.stringValue = "正在扫描…"
        keepOneButton.isEnabled = false
        renderBody([makeStatusCard("正在扫描主目录并按文件内容比对，较大的文件需要多等一会儿…")])

        let minSize = Self.thresholds[thresholdIndex].bytes
        runScan(title: "正在扫描重复文件…") { progress in
            .duplicates(CleanerScanner.scanDuplicates(minSize: minSize, progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .duplicates(result) = output else { return }
            self.isScanning = false
            self.apply(result)
        }
    }

    @discardableResult
    override func restoreAfterScan() -> Bool {
        let wasDeleting = isDeleting
        isScanning = false
        isDeleting = false
        thresholdPopup.isEnabled = true
        keepOneButton.isEnabled = false
        groups = []
        cards = []
        totalGroups = 0
        totalReclaimable = 0
        truncated = false
        if wasDeleting {
            // A cancelled batch may already have moved some copies to the
            // Trash, so the old grouping can no longer be trusted.
            summaryLabel.stringValue = "已取消清理"
            renderBody([makeStatusCard(
                "已取消清理，部分副本可能已移到废纸篓。点击下方的「重新扫描」查看最新结果。")])
            return true
        }
        summaryLabel.stringValue = "已取消"
        renderBody([makeStatusCard("已取消扫描。点击下方的「重新扫描」再次查找重复文件。")])
        return true
    }

    @objc private func thresholdChanged() {
        guard !isDeleting else { return }
        thresholdIndex = max(0, min(thresholdPopup.indexOfSelectedItem,
                                     Self.thresholds.count - 1))
        startScan()
    }

    private func apply(_ result: DuplicatesScanResult) {
        groups = result.groups
        totalGroups = result.totalGroups
        totalReclaimable = result.totalReclaimable
        truncated = result.truncated
        resetInspect()
        rebuildCards(preservingExpansion: false)
        if cards.isEmpty {
            renderBody([makeStatusCard(
                "没有发现超过 \(Self.thresholds[thresholdIndex].title) 的重复文件。")])
        } else {
            renderBody(cards)
        }
        updateSummary()
        updateFooter()
    }

    private func rebuildCards(preservingExpansion: Bool) {
        let expandedIDs = preservingExpansion
            ? Set(cards.filter { $0.isExpanded }.map(\.groupID)) : []
        cards = []
        for (index, group) in groups.enumerated() {
            let expanded = preservingExpansion
                ? expandedIDs.contains(group.id)
                : index < Self.initiallyExpandedCards
            let card = CleanerDuplicateGroupCard(group: group,
                                                 width: contentWidth,
                                                 expanded: expanded)
            card.onSelectionChanged = { [weak self] in
                self?.refreshFromCard(groupID: group.id)
            }
            card.onInspect = { [weak self] item in self?.inspectItem(item) }
            card.onBlockedSelection = { [weak self] in
                self?.toast("每组至少要保留一份副本", symbol: "exclamationmark.triangle.fill")
            }
            cards.append(card)
        }
    }

    /// The card owns its per-row selection; the page keeps the authoritative
    /// copy so the footer total stays in sync.
    private func refreshFromCard(groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }),
              let card = cards.first(where: { $0.groupID == groupID }) else { return }
        groups[index] = card.currentGroup
        updateFooter()
    }

    private func updateSummary() {
        guard totalGroups > 0 else {
            summaryLabel.stringValue = "没有发现重复文件"
            return
        }
        var text = "\(totalGroups) 组重复 · 最多可回收 \(CleanerFormat.size(totalReclaimable))"
        if truncated { text += " · 仅显示前 \(groups.count) 组" }
        summaryLabel.stringValue = text
    }

    // MARK: - Selection

    private var selectedItems: [CleanItem] {
        groups.flatMap(\.selectedItems)
    }

    private func updateFooter() {
        // The footer belongs to the delete progress while a batch runs; a
        // checkbox toggle during the batch must not replace it with the idle
        // bar (which hides the stop button and the progress indicator).
        guard !isDeleting else { return }
        let selected = selectedItems
        let bytes = selected.reduce(Int64(0)) { $0 + $1.byteSize }
        keepOneButton.isEnabled = !groups.isEmpty
        guard !groups.isEmpty else {
            setFooter(mode: .idle,
                      label: "没有发现重复文件，点击「重新扫描」再次查找",
                      primaryTitle: "重新扫描",
                      primaryEnabled: true,
                      action: { [weak self] in self?.startScan() })
            return
        }
        setFooter(mode: .idle,
                  label: selected.isEmpty
                    ? "勾选要清理的副本，或点击一行查看详情"
                    : "已选 \(selected.count) 个副本 · \(CleanerFormat.size(bytes))",
                  primaryTitle: "移到废纸篓",
                  primaryEnabled: !selected.isEmpty,
                  action: selected.isEmpty ? nil : { [weak self] in self?.trashSelected() })
    }

    @objc private func resetKeepOne() {
        guard !isDeleting, cards.count == groups.count else { return }
        for (index, card) in cards.enumerated() {
            card.resetToKeepOne()
            groups[index] = card.currentGroup
        }
        updateFooter()
    }

    // MARK: - Inspect

    private func inspectItem(_ item: CleanItem) {
        inspect(item: item) { [weak self] (id: UUID, advice: CleanerAdviceInfo) in
            // A "建议保留" copy is unchecked so it can never go out by accident.
            guard advice.level == .keep else { return }
            self?.deselect(itemID: id)
        }
    }

    private func deselect(itemID: UUID) {
        guard let cardIndex = cards.firstIndex(where: {
            $0.currentGroup.items.contains { $0.id == itemID }
        }) else { return }
        guard cards[cardIndex].setItemSelected(id: itemID, selected: false) else { return }
        groups[cardIndex] = cards[cardIndex].currentGroup
        updateFooter()
    }

    // MARK: - Delete

    private func trashSelected() {
        let selected = selectedItems
        guard !selected.isEmpty, !isDeleting else { return }
        guard confirm(title: "将 \(selected.count) 个重复副本移到废纸篓？", items: selected) else {
            return
        }
        isDeleting = true
        // A threshold change during a batch calls startScan -> runScan ->
        // cancelAll, which drops the delete worker (and its result) while the
        // files are already on their way to the Trash.
        thresholdPopup.isEnabled = false
        keepOneButton.isEnabled = false
        runDelete(title: "正在移到废纸篓…") { progress in
            CleanerService.delete(items: selected, progress: progress)
        } complete: { [weak self] result in
            guard let self else { return }
            self.isDeleting = false
            self.thresholdPopup.isEnabled = true
            // Failures carry their own UUID — match by URL so a partially
            // failed batch keeps the failed copies visible and selected.
            let failedPaths = Set(result.failures.map { $0.url.standardizedFileURL.path })
            let removed = selected.filter {
                !failedPaths.contains($0.url.standardizedFileURL.path)
            }
            let removedIDs = Set(removed.map(\.id))
            let removedBytes = removed.reduce(Int64(0)) { $0 + $1.byteSize }
            let droppedGroups = self.dropDeleted(ids: removedIDs)
            self.totalGroups = max(0, self.totalGroups - droppedGroups)
            self.totalReclaimable = max(0, self.totalReclaimable - removedBytes)
            // A truncated scan counts hidden groups in totalGroups; once every
            // shown group is gone, "前 0 组" is meaningless — ask for a rescan.
            if self.groups.isEmpty {
                self.totalGroups = 0
                self.totalReclaimable = 0
                self.truncated = false
            }
            self.resetInspect()
            self.rebuildCards(preservingExpansion: true)
            if self.cards.isEmpty {
                self.renderBody([self.makeStatusCard(
                    "没有发现超过 \(Self.thresholds[self.thresholdIndex].title) 的重复文件。")])
            } else {
                self.renderBody(self.cards)
            }
            self.updateSummary()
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

    /// Removes deleted copies from the groups and drops groups that no longer
    /// have at least two copies. Returns how many groups disappeared.
    private func dropDeleted(ids: Set<UUID>) -> Int {
        guard !ids.isEmpty else { return 0 }
        let before = groups.count
        groups = groups.compactMap { group in
            var updated = group
            updated.items.removeAll { ids.contains($0.id) }
            return updated.items.count >= 2 ? updated : nil
        }
        return before - groups.count
    }
}

// MARK: - Duplicate group card

/// One set of identical files: header (icon, name, copy count, selected size,
/// expand chevron) plus lazily built rows. A group can never have every row
/// checked — the toggle that would check the last unchecked copy is refused
/// and reported through `onBlockedSelection`.
@MainActor
final class CleanerDuplicateGroupCard: NSView {

    var onSelectionChanged: (() -> Void)?
    var onInspect: ((CleanItem) -> Void)?
    var onBlockedSelection: (() -> Void)?

    private(set) var currentGroup: DuplicateGroup
    var groupID: UUID { currentGroup.id }
    private(set) var isExpanded = false

    private let content = NSStackView()
    private let itemsStack = NSStackView()
    private let itemsContainer = NSView()
    private let tileHost = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let reclaimableLabel = NSTextField(labelWithString: "")
    private let expandButton = Theme.iconButton(symbol: "chevron.right")
    private var rows: [UUID: CleanerItemRow] = [:]
    private var didBuildRows = false
    private var isSyncing = false

    init(group: DuplicateGroup, width: CGFloat, expanded: Bool) {
        self.currentGroup = group
        super.init(frame: .zero)
        build(width: width)
        apply()
        if expanded { setExpanded(true) }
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

    // MARK: Build

    private func build(width: CGFloat) {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = Theme.rowSpacing
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let pad = Theme.cardPadding
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        tileHost.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tileHost.widthAnchor.constraint(equalToConstant: 24),
            tileHost.heightAnchor.constraint(equalToConstant: 24),
        ])

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        countLabel.font = Theme.caption()
        countLabel.textColor = .tertiaryLabelColor
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        reclaimableLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        reclaimableLabel.alignment = .right
        reclaimableLabel.setContentHuggingPriority(.required, for: .horizontal)
        reclaimableLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        expandButton.target = self
        expandButton.action = #selector(toggleExpanded)
        expandButton.toolTip = "展开 / 折叠副本"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // `width` is the CARD width; everything inside is inset by `pad`.
        let inner = width - pad * 2
        let headerRow = NSStackView(views: [tileHost, titleLabel, countLabel, spacer,
                                            reclaimableLabel, expandButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: inner).isActive = true

        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 2
        itemsStack.translatesAutoresizingMaskIntoConstraints = false
        itemsStack.widthAnchor.constraint(equalToConstant: inner - 26).isActive = true

        itemsContainer.addSubview(itemsStack)
        itemsContainer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            itemsStack.leadingAnchor.constraint(equalTo: itemsContainer.leadingAnchor, constant: 26),
            itemsStack.trailingAnchor.constraint(equalTo: itemsContainer.trailingAnchor),
            itemsStack.topAnchor.constraint(equalTo: itemsContainer.topAnchor, constant: 2),
            itemsStack.bottomAnchor.constraint(equalTo: itemsContainer.bottomAnchor, constant: -2),
        ])
        itemsContainer.isHidden = true

        content.addArrangedSubview(headerRow)
        content.addArrangedSubview(itemsContainer)
    }

    private func apply() {
        titleLabel.stringValue = currentGroup.displayName
        titleLabel.toolTip = currentGroup.items.first.map { CleanerFormat.path($0.url) }
        countLabel.stringValue = "\(currentGroup.items.count) 份相同"
        countLabel.toolTip = "内容完全相同（SHA-256 一致）的 \(currentGroup.items.count) 份副本，"
            + "每份 \(CleanerFormat.size(currentGroup.byteSize))"
        updateReclaimableLabel()
        applyTile()
    }

    private func applyTile() {
        for view in tileHost.subviews { view.removeFromSuperview() }
        let kind = currentGroup.items.first?.kind ?? .other
        let base = kind.color
        let tile = IconTileView(symbol: kind.symbol, side: 24,
                                colors: [base.withAlphaComponent(0.85), base])
        tileHost.addSubview(tile)
        NSLayoutConstraint.activate([
            tile.leadingAnchor.constraint(equalTo: tileHost.leadingAnchor),
            tile.trailingAnchor.constraint(equalTo: tileHost.trailingAnchor),
            tile.topAnchor.constraint(equalTo: tileHost.topAnchor),
            tile.bottomAnchor.constraint(equalTo: tileHost.bottomAnchor),
        ])
    }

    private func updateReclaimableLabel() {
        let count = currentGroup.selectedItems.count
        if count == 0 {
            reclaimableLabel.stringValue = "未选择"
            reclaimableLabel.textColor = .tertiaryLabelColor
        } else {
            reclaimableLabel.stringValue = "已选 \(count) 份 · "
                + CleanerFormat.size(currentGroup.selectedSize)
            reclaimableLabel.textColor = .labelColor
        }
    }

    // MARK: Expansion / rows

    func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        if expanded { ensureRowsBuilt() }
        itemsContainer.isHidden = !expanded
        Theme.setSymbol(expanded ? "chevron.down" : "chevron.right", on: expandButton)
    }

    @objc private func toggleExpanded() {
        setExpanded(!isExpanded)
    }

    private func ensureRowsBuilt() {
        guard !didBuildRows else { return }
        didBuildRows = true
        for item in currentGroup.items {
            let id = item.id
            let row = CleanerItemRow(item: item, width: 0)
            row.onToggle = { [weak self, weak row] selected in
                self?.handleToggle(id: id, selected: selected, row: row)
            }
            row.onInspect = { [weak self] in self?.inspectItem(id: id) }
            rows[id] = row
            itemsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: itemsStack.widthAnchor).isActive = true
        }
    }

    private func inspectItem(id: UUID) {
        guard let item = currentGroup.items.first(where: { $0.id == id }) else { return }
        onInspect?(item)
    }

    // MARK: Selection

    private func handleToggle(id: UUID, selected: Bool, row: CleanerItemRow?) {
        guard !isSyncing,
              let index = currentGroup.items.firstIndex(where: { $0.id == id }) else { return }
        if selected, !hasOtherUnchecked(besides: index) {
            row?.setChecked(false)
            onBlockedSelection?()
            return
        }
        currentGroup.items[index].isSelected = selected
        updateReclaimableLabel()
        onSelectionChanged?()
    }

    /// True unless this item is the ONLY unchecked copy left in the group.
    private func hasOtherUnchecked(besides index: Int) -> Bool {
        currentGroup.items.indices.contains { other in
            other != index && !currentGroup.items[other].isSelected
        }
    }

    /// Programmatic per-item update (AI "建议保留" unchecks a row). Returns
    /// false when the change was refused because it would check every copy.
    @discardableResult
    func setItemSelected(id: UUID, selected: Bool) -> Bool {
        guard let index = currentGroup.items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        guard currentGroup.items[index].isSelected != selected else { return true }
        if selected, !hasOtherUnchecked(besides: index) { return false }
        isSyncing = true
        currentGroup.items[index].isSelected = selected
        rows[id]?.setChecked(selected)
        isSyncing = false
        updateReclaimableLabel()
        return true
    }

    /// Restores the default selection: keep the oldest copy (index 0) and
    /// check every other copy.
    func resetToKeepOne() {
        guard currentGroup.items.count >= 2 else { return }
        isSyncing = true
        for index in currentGroup.items.indices {
            let keep = index == 0
            currentGroup.items[index].isSelected = !keep
            rows[currentGroup.items[index].id]?.setChecked(!keep)
        }
        isSyncing = false
        updateReclaimableLabel()
    }
}
