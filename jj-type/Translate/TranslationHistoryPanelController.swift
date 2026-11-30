//
//  TranslationHistoryPanelController.swift
//  jj-type
//
//  Translation history popover on the launcher skeleton: one non-activating
//  HUD, type to search, ⏎ puts the record back into the translation window,
//  ⌘F toggles its favourite flag, ⌥⌫ deletes it, esc / outside click closes.
//
//  Rebuild-from-array policy: the list is at most a few hundred rows, so it is
//  filtered and reloaded wholesale. Rows are reused cells with a fixed height,
//  never re-created per keystroke.
//

import AppKit

final class TranslationHistoryPanelController: NSWindowController {
    /// Fires with the picked record: the translation window refills itself.
    var onPick: ((TranslationRecord) -> Void)?

    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private let favoriteFilter = NSButton(checkboxWithTitle: "只看收藏", target: nil, action: nil)
    private var listHeightConstraint: NSLayoutConstraint!
    private var outsideMonitors: [Any] = []
    private var keyMonitor: Any?

    private var allRecords: [TranslationRecord] = []
    private var filtered: [TranslationRecord] = []
    private var selectedIndex = -1

    /// Keystroke filtering at 60 ms, the HUD resize at 250 ms — the launcher's
    /// numbers (re-blurring the backdrop is the expensive part).
    private var filterGeneration = 0
    private var pendingFilter: DispatchWorkItem?
    private static let filterDelay: TimeInterval = 0.06
    private var resizeGeneration = 0
    private var pendingResize: DispatchWorkItem?
    private static let resizeDelay: TimeInterval = 0.25

    private static let width: CGFloat = 640
    private static let rowHeight: CGFloat = 52
    private static let maxVisibleRows = 7

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    convenience init() {
        let panel = TranslationHistoryPanel(contentRect:
                                            NSRect(x: 0, y: 0, width: Self.width, height: 160),
                                           styleMask: [.borderless, .nonactivatingPanel],
                                           backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        self.init(window: panel)

        let content = NSVisualEffectView()
        content.material = .hudWindow
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = 12
        content.layer?.masksToBounds = true
        panel.contentView = content
        buildLayout(in: content)
    }

    // MARK: - Public API

    var isVisible: Bool { window?.isVisible ?? false }

    func present() {
        allRecords = TranslationHistoryStore.shared.displayRecords
        cancelPendingFilter()
        searchField.stringValue = ""
        favoriteFilter.state = .off
        rebuildRows(immediateResize: true)
        positionWindow()
        guard let window else { return }
        window.orderFrontRegardless()
        window.makeKey()
        window.makeFirstResponder(searchField)
        installOutsideMonitors()
        installKeyMonitor()
        // Safety net (launcher pattern): a Space that refuses key status would
        // leave the panel visible but deaf.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window,
                  window.isVisible, !window.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKey()
            window.makeFirstResponder(self.searchField)
        }
    }

    func dismiss() {
        cancelPendingFilter()
        cancelPendingResize()
        removeOutsideMonitors()
        removeKeyMonitor()
        window?.orderOut(nil)
    }

    // MARK: - Layout

    private func buildLayout(in content: NSView) {
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 20, weight: .light)
        searchField.placeholderString = "搜索翻译历史…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        favoriteFilter.font = .systemFont(ofSize: 12)
        favoriteFilter.contentTintColor = Theme.accent
        favoriteFilter.target = self
        favoriteFilter.action = #selector(favoriteFilterChanged)
        favoriteFilter.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        footer.stringValue = "⏎ 回填到翻译窗口 · ⌘F 收藏 · ⌥⌫ 删除 · esc 关闭"
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(searchField)
        content.addSubview(favoriteFilter)
        content.addSubview(separator)
        content.addSubview(scroll)
        content.addSubview(emptyLabel)
        content.addSubview(footer)

        listHeightConstraint = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: favoriteFilter.leadingAnchor,
                                                  constant: -12),
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            searchField.heightAnchor.constraint(equalToConstant: 26),

            favoriteFilter.trailingAnchor.constraint(equalTo: content.trailingAnchor,
                                                     constant: -16),
            favoriteFilter.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            separator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),

            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            listHeightConstraint,

            emptyLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            emptyLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
    }

    private func positionWindow() {
        guard let window else { return }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        var frame = window.frame
        frame.origin.x = min(max(visible.midX - frame.width / 2, visible.minX + 8),
                             visible.maxX - frame.width - 8)
        frame.origin.y = visible.maxY - frame.height - min(140, visible.height * 0.2)
        window.setFrame(frame, display: false)
    }

    // MARK: - Coalescing (launcher patterns)

    private func scheduleRebuildRows() {
        pendingFilter?.cancel()
        filterGeneration += 1
        let generation = filterGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, generation == self.filterGeneration else { return }
            self.pendingFilter = nil
            self.rebuildRows()
        }
        pendingFilter = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.filterDelay, execute: work)
    }

    private func cancelPendingFilter() {
        pendingFilter?.cancel()
        pendingFilter = nil
        filterGeneration += 1
    }

    private func flushPendingFilterIfNeeded() {
        guard pendingFilter != nil else { return }
        cancelPendingFilter()
        rebuildRows()
    }

    private func scheduleResize() {
        pendingResize?.cancel()
        resizeGeneration += 1
        let generation = resizeGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, generation == self.resizeGeneration else { return }
            self.pendingResize = nil
            self.applyRowGeometry()
        }
        pendingResize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resizeDelay, execute: work)
    }

    private func cancelPendingResize() {
        pendingResize?.cancel()
        pendingResize = nil
        resizeGeneration += 1
    }

    private func applyRowGeometry() {
        guard let window, let content = window.contentView else { return }
        let visibleRows = min(filtered.count, Self.maxVisibleRows)
        let targetListHeight = filtered.isEmpty ? 26 : CGFloat(visibleRows) * Self.rowHeight
        let heightChanged = abs(listHeightConstraint.constant - targetListHeight) > 0.5
        listHeightConstraint.constant = targetListHeight
        guard heightChanged else { return }
        content.layoutSubtreeIfNeeded()
        let height = max(150, content.fittingSize.height)
        guard abs(window.frame.height - height) > 0.5 else { return }
        var frame = window.frame
        let top = frame.maxY
        frame.size = NSSize(width: Self.width, height: height)
        frame.origin.y = top - height
        window.setFrame(frame, display: true)
    }

    // MARK: - Rows

    private func rebuildRows(immediateResize: Bool = false) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let onlyFavorites = favoriteFilter.state == .on
        filtered = allRecords.filter { record in
            guard !onlyFavorites || record.isFavorite else { return false }
            guard !query.isEmpty else { return true }
            return record.input.localizedStandardContains(query)
                || record.output.localizedStandardContains(query)
        }
        tableView.reloadData()
        selectedIndex = filtered.isEmpty ? -1 : 0
        applySelection()
        updateEmptyLabel(query: query)
        if immediateResize {
            cancelPendingResize()
            applyRowGeometry()
        } else {
            scheduleResize()
        }
    }

    private func updateEmptyLabel(query: String) {
        let shouldHide = !filtered.isEmpty
        if emptyLabel.isHidden != shouldHide { emptyLabel.isHidden = shouldHide }
        guard shouldHide else { return }
        let text: String
        if allRecords.isEmpty {
            text = "还没有翻译记录 · 用 ⌥D 或 ⌥E 翻译一次就会出现在这里"
        } else if query.isEmpty {
            text = "没有收藏的翻译记录"
        } else {
            text = "没有匹配「\(query)」的记录"
        }
        if emptyLabel.stringValue != text { emptyLabel.stringValue = text }
    }

    private func applySelection() {
        guard selectedIndex >= 0, selectedIndex < filtered.count else {
            tableView.deselectAll(nil)
            return
        }
        let indexes = IndexSet(integer: selectedIndex)
        if tableView.selectedRowIndexes != indexes {
            tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        if selectedIndex > 1 { tableView.scrollRowToVisible(selectedIndex) }
    }

    private func moveSelection(by delta: Int) {
        flushPendingFilterIfNeeded()
        guard !filtered.isEmpty else { return }
        selectedIndex = max(0, min(filtered.count - 1, selectedIndex + delta))
        applySelection()
    }

    private func submit() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let record = filtered[selectedIndex]
        dismiss()
        onPick?(record)
    }

    /// ⌘F: toggles favourite. The row is updated in place (no full rebuild)
    /// unless the 只看收藏 filter is on, where the record has to disappear.
    private func toggleFavoriteSelected() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let record = filtered[selectedIndex]
        TranslationHistoryStore.shared.toggleFavorite(record.id)
        allRecords = TranslationHistoryStore.shared.displayRecords
        if favoriteFilter.state == .on {
            rebuildRows(immediateResize: false)
            return
        }
        if let newValue = allRecords.first(where: { $0.id == record.id }) {
            filtered[selectedIndex] = newValue
            tableView.reloadData(forRowIndexes: IndexSet(integer: selectedIndex),
                                 columnIndexes: IndexSet(integer: 0))
        }
    }

    /// ⌥⌫: delete the selected record, keeping the selection on its neighbour.
    private func removeSelectedRecord() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let record = filtered[selectedIndex]
        TranslationHistoryStore.shared.remove(record.id)
        allRecords = TranslationHistoryStore.shared.displayRecords
        let keptIndex = selectedIndex
        rebuildRows(immediateResize: false)
        if !filtered.isEmpty {
            selectedIndex = min(keptIndex, filtered.count - 1)
            applySelection()
        }
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < filtered.count else { return }
        selectedIndex = row
        submit()
    }

    @objc private func favoriteFilterChanged() {
        rebuildRows(immediateResize: false)
        window?.makeFirstResponder(searchField)
    }

    // MARK: - Key interception

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                // ⌘F (keyCode 3) = favourite toggle.
                if event.keyCode == 3, flags.contains(.command) {
                    self.toggleFavoriteSelected()
                    return nil
                }
                // ⌥⌫ (keyCode 51) = delete.
                if event.keyCode == 51, flags.contains(.option) {
                    self.removeSelectedRecord()
                    return nil
                }
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: - Outside click

    private func installOutsideMonitors() {
        guard outsideMonitors.isEmpty else { return }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.handleOutsideClick() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            MainActor.assumeIsolated { self?.handleOutsideClick() }
            return event
        }
        outsideMonitors = [global, local].compactMap { $0 }
    }

    private func removeOutsideMonitors() {
        outsideMonitors.forEach { NSEvent.removeMonitor($0) }
        outsideMonitors = []
    }

    private func handleOutsideClick() {
        guard let window, window.isVisible else { return }
        if !window.frame.contains(NSEvent.mouseLocation) {
            dismiss()
        }
    }
}

// MARK: - Search field behaviour

extension TranslationHistoryPanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        scheduleRebuildRows()
    }

    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }
}

// MARK: - Table

extension TranslationHistoryPanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row < filtered.count else { return nil }
        let cell = (tableView.makeView(withIdentifier: HistoryCell.reuseIdentifier,
                                       owner: self) as? HistoryCell)
            ?? HistoryCell(frame: .zero)
        cell.configure(record: filtered[row], formatter: Self.relativeFormatter)
        return cell
    }
}

/// One reusable history row: pin marker + source line, translation line, meta.
private final class HistoryCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("translationHistoryCell")

    private let pinView = NSImageView()
    private let sourceLabel = NSTextField(labelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        pinView.imageScaling = .scaleProportionallyDown
        pinView.contentTintColor = Theme.accent
        pinView.translatesAutoresizingMaskIntoConstraints = false

        sourceLabel.font = .systemFont(ofSize: 13, weight: .medium)
        sourceLabel.lineBreakMode = .byTruncatingTail
        targetLabel.font = .systemFont(ofSize: 12)
        targetLabel.textColor = .secondaryLabelColor
        targetLabel.lineBreakMode = .byTruncatingTail
        metaLabel.font = .systemFont(ofSize: 10.5)
        metaLabel.textColor = .tertiaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail

        let texts = NSStackView(views: [sourceLabel, targetLabel, metaLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false

        addSubview(pinView)
        addSubview(texts)
        NSLayoutConstraint.activate([
            pinView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            pinView.centerYAnchor.constraint(equalTo: centerYAnchor),
            pinView.widthAnchor.constraint(equalToConstant: 12),
            pinView.heightAnchor.constraint(equalToConstant: 12),

            texts.leadingAnchor.constraint(equalTo: pinView.trailingAnchor, constant: 8),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(record: TranslationRecord, formatter: RelativeDateTimeFormatter) {
        pinView.image = record.isFavorite
            ? NSImage(systemSymbolName: "star.fill", accessibilityDescription: "收藏")
            : nil
        let source = record.input.replacingOccurrences(of: "\n", with: " ")
        let target = record.output.replacingOccurrences(of: "\n", with: " ")
        sourceLabel.stringValue = source
        targetLabel.stringValue = target
        let relative = formatter.localizedString(for: record.date, relativeTo: Date())
        metaLabel.stringValue = "\(relative) · \(record.provider)"
    }
}

/// Borderless panels cannot become key by default — without key status the
/// search field never receives keystrokes.
private final class TranslationHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
