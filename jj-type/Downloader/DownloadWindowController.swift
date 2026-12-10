//
//  DownloadWindowController.swift
//  jj-type
//
//  Minimal download window for M1: paste a URL, watch the task row (progress,
//  speed, ETA, connection count), pause/resume. Downloads keep running in
//  DownloadManager after the window is closed; reopening restores the list.
//

import AppKit

// MARK: - Formatting

nonisolated enum DownloadFormat {
    static func bytes(_ value: Int64) -> String {
        guard value > 0 else { return "0 字节" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func speed(_ value: Double) -> String {
        guard value >= 1 else { return "0 KB/s" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file) + "/s"
    }

    static func eta(remaining: Int64, speed: Double) -> String? {
        guard speed > 1, remaining > 0 else { return nil }
        let seconds = Int(Double(remaining) / speed)
        if seconds < 60 {
            return "\(max(seconds, 1)) 秒"
        }
        if seconds < 3600 {
            return "\(seconds / 60) 分"
        }
        return "\(seconds / 3600) 小时 \((seconds % 3600) / 60) 分"
    }
}

// MARK: - Small views

/// Top-left origin container: without it the clip view pins a short document
/// to the BOTTOM of the visible area (same lesson as the cleaner pages).
final class DownloadFlippedContainer: NSView {
    override var isFlipped: Bool { true }
}

/// Rounded input card around the URL field — the market-standard look
/// (Motrix / Folx / 迅雷): one contained row with a leading link glyph,
/// borderless field and the primary action inside.
final class DownloadInputCard: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
    }
}

final class DownloadProgressBar: NSView {
    var progress: Double = 0 {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 5)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        track.fill()

        let clamped = min(max(progress, 0), 1)
        guard clamped > 0, bounds.width > 0 else { return }
        let width = max(bounds.width * CGFloat(clamped), 4)
        let fillRect = NSRect(x: 0, y: 0, width: min(width, bounds.width), height: bounds.height)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        (clamped >= 1 ? NSColor.systemGreen : Theme.accent).setFill()
        fill.fill()
    }
}

final class DownloadRowView: NSView {
    var onToggle: (() -> Void)?
    var onReveal: (() -> Void)?
    var onDelete: (() -> Void)?
    var onSelect: ((Bool) -> Void)?

    private let selectionCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let titleLabel = NSTextField(labelWithString: "准备中…")
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = DownloadProgressBar()
    private let toggleButton = Theme.iconButton(symbol: "pause.fill", toolTip: "暂停")
    private let revealButton = Theme.iconButton(symbol: "folder", toolTip: "在 Finder 中显示")
    private let deleteButton = Theme.iconButton(symbol: "trash", toolTip: "删除任务")
    private let tile = IconTileView(symbol: "arrow.down.circle",
                                    side: 28,
                                    colors: [Theme.accentDeep, Theme.accent])

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        selectionCheckbox.translatesAutoresizingMaskIntoConstraints = false
        selectionCheckbox.controlSize = .small
        selectionCheckbox.target = self
        selectionCheckbox.action = #selector(selectClicked)
        selectionCheckbox.setAccessibilityLabel("选择任务")

        titleLabel.font = Theme.bodyMedium()
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        // Filenames are long; the label must yield width to the action buttons
        // instead of pushing them off the row (it renders as "abc…xyz").
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.translatesAutoresizingMaskIntoConstraints = false

        toggleButton.target = self
        toggleButton.action = #selector(toggleClicked)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        deleteButton.target = self
        deleteButton.action = #selector(deleteClicked)

        let actions = NSStackView(views: [toggleButton, revealButton, deleteButton])
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.translatesAutoresizingMaskIntoConstraints = false

        addSubview(selectionCheckbox)
        addSubview(tile)
        addSubview(titleLabel)
        addSubview(statusLabel)
        addSubview(progressBar)
        addSubview(actions)

        NSLayoutConstraint.activate([
            selectionCheckbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            selectionCheckbox.centerYAnchor.constraint(equalTo: tile.centerYAnchor),

            tile.leadingAnchor.constraint(equalTo: selectionCheckbox.trailingAnchor, constant: 8),
            tile.topAnchor.constraint(equalTo: topAnchor, constant: 12),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            actions.topAnchor.constraint(equalTo: topAnchor, constant: 10),

            titleLabel.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -10),

            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),

            progressBar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            progressBar.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            progressBar.heightAnchor.constraint(equalToConstant: 5),
            progressBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }

    func setSelected(_ selected: Bool) {
        selectionCheckbox.state = selected ? .on : .off
    }

    @objc private func selectClicked() {
        onSelect?(selectionCheckbox.state == .on)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 10
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }

    func update(snapshot: DownloadSnapshot?, record: DownloadRecord, fileMissing: Bool) {
        let state = snapshot?.state ?? record.state
        let name = snapshot?.fileName ?? record.fileName
        titleLabel.stringValue = name.isEmpty ? "正在探测链接…" : name
        titleLabel.toolTip = (record.directoryPath as NSString).appendingPathComponent(name)

        let total = snapshot?.totalBytes ?? record.totalBytes
        let done = snapshot?.downloadedBytes ?? record.downloadedBytes
        let speed = snapshot?.bytesPerSecond ?? 0
        let connectionCount = snapshot?.connections ?? record.connections
        let pieceCount = snapshot?.pieceCount ?? record.pieceCount
        let finishedPieces = snapshot?.completedPieces ?? record.completedPieces
        // HLS tasks have no Content-Length; their progress is the segment count.
        let isHLS = total <= 0 && pieceCount > 0

        let progress: Double
        if state == .completed {
            progress = 1
        } else if total > 0 {
            progress = min(1, max(0, Double(done) / Double(total)))
        } else if isHLS {
            progress = min(1, max(0, Double(finishedPieces) / Double(pieceCount)))
        } else {
            progress = 0
        }
        progressBar.progress = progress

        switch state {
        case .queued:
            statusLabel.stringValue = "准备中…"
        case .probing:
            statusLabel.stringValue = "正在探测链接…"
        case .running:
            if isHLS {
                statusLabel.stringValue = "\(finishedPieces)/\(pieceCount) 段 · "
                    + "\(DownloadFormat.speed(speed)) · \(DownloadFormat.bytes(done))"
            } else {
                let percent = Int((progress * 100).rounded())
                var text = "\(percent)% · \(DownloadFormat.speed(speed)) · "
                    + "\(DownloadFormat.bytes(done)) / \(DownloadFormat.bytes(total))"
                if connectionCount > 0 {
                    text += " · \(connectionCount) 连接"
                }
                if let eta = DownloadFormat.eta(remaining: max(0, total - done), speed: speed) {
                    text += " · 剩余 \(eta)"
                }
                statusLabel.stringValue = text
            }
        case .paused:
            if isHLS {
                statusLabel.stringValue = "已暂停 · \(finishedPieces)/\(pieceCount) 段 · "
                    + DownloadFormat.bytes(done)
            } else {
                statusLabel.stringValue = "已暂停 · \(DownloadFormat.bytes(done)) / "
                    + DownloadFormat.bytes(total)
            }
        case .verifying:
            statusLabel.stringValue = "正在校验并保存…"
        case .completed:
            statusLabel.stringValue = fileMissing
                ? "文件已被删除 · 可重新下载"
                : "已完成 · \(DownloadFormat.bytes(total))"
        case .failed:
            statusLabel.stringValue = record.errorText ?? snapshot?.errorText ?? "下载失败"
        }
        statusLabel.textColor = state == .failed
            ? .systemRed
            : (state == .completed && fileMissing ? .systemOrange : .secondaryLabelColor)

        revealButton.isEnabled = !(state == .completed && fileMissing)

        switch state {
        case .running, .probing, .queued:
            // Probing may spend up to a minute on a dead server; queued may
            // wait on the concurrent-task cap. Both must be stoppable.
            Theme.setSymbol("pause.fill", on: toggleButton)
            toggleButton.isEnabled = true
            toggleButton.toolTip = "暂停"
        case .paused, .failed:
            Theme.setSymbol("play.fill", on: toggleButton)
            toggleButton.isEnabled = true
            toggleButton.toolTip = "继续"
        case .completed:
            if fileMissing {
                // The file is gone but the record is not: offer a fresh start.
                Theme.setSymbol("arrow.clockwise", on: toggleButton)
                toggleButton.isEnabled = true
                toggleButton.toolTip = "重新下载"
            } else {
                Theme.setSymbol("checkmark", on: toggleButton)
                toggleButton.isEnabled = false
                toggleButton.toolTip = "已完成"
            }
        case .verifying:
            Theme.setSymbol("hourglass", on: toggleButton)
            toggleButton.isEnabled = false
            toggleButton.toolTip = "请稍候"
        }
    }

    @objc private func toggleClicked() {
        onToggle?()
    }

    @objc private func revealClicked() {
        onReveal?()
    }

    @objc private func deleteClicked() {
        onDelete?()
    }
}

// MARK: - Window

final class DownloadWindowController: NSWindowController, NSWindowDelegate {
    var onClosed: (() -> Void)?

    private let urlField = NSTextField()
    private let addButton = Theme.primaryButton("开始下载", symbol: "arrow.down.to.line")
    private let inputCard = DownloadInputCard()
    private let linkIcon = NSImageView()
    private let messageLabel = Theme.hint("")
    private let scrollView = NSScrollView()
    private let rowsStack = NSStackView()
    private let documentView = DownloadFlippedContainer()
    private let emptyLabel = NSTextField(labelWithString: "还没有下载任务，粘贴链接开始")
    private let tabControl = NSSegmentedControl(labels: ["下载中", "已暂停", "已完成"],
                                                trackingMode: .selectOne,
                                                target: nil, action: nil)
    private let selectAllCheckbox = NSButton(checkboxWithTitle: "全选", target: nil, action: nil)
    private let invertButton = Theme.button("反选")
    private let deleteSelectedButton = Theme.button("删除所选", symbol: "trash")
    private var rows: [UUID: DownloadRowView] = [:]
    /// Ids ticked in the current tab. Cleared on tab switch so a hidden row can
    /// never be deleted by accident.
    private var selectedIDs: Set<UUID> = []
    private var visibleRecords: [DownloadRecord] = []

    private var manager: DownloadManager { DownloadManager.shared }

    private enum DownloadTab: Int {
        case active = 0
        case paused = 1
        case completed = 2

        func contains(_ state: DownloadState) -> Bool {
            switch self {
            case .active:
                return state == .queued || state == .probing
                    || state == .running || state == .verifying
            case .paused:
                // Failed tasks live with paused ones: both are retryable with
                // the same ▶ button.
                return state == .paused || state == .failed
            case .completed:
                return state == .completed
            }
        }

        var emptyText: String {
            switch self {
            case .active: return "没有下载中的任务"
            case .paused: return "没有已暂停的任务"
            case .completed: return "没有已完成的任务"
            }
        }
    }

    convenience init() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 520))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "JJType 下载器"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .normal
        // Deliberately NOT .canJoinAllSpaces: the window belongs to the Space
        // it was opened on instead of trailing the user across every desktop.
        window.minSize = NSSize(width: 560, height: 380)
        if !window.setFrameUsingName("jjtype.downloadWindow") {
            window.center()
        }
        window.setFrameAutosaveName("jjtype.downloadWindow")

        self.init(window: window)
        window.delegate = self
        window.contentView = content
        buildLayout(in: content)
    }

    // MARK: Public API

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(urlField)
        // Market-style convenience (Motrix / 迅雷): a copied http(s) link is
        // already sitting in the field when the window opens.
        prefillFromClipboardIfPossible()
        // The save directory is configurable; pick up a change made while the
        // window was closed.
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.stringValue = directoryHint
        manager.onUpdate = { [weak self] in self?.applySnapshots() }
        // A file removed while the window was closed must already show as
        // 已删除 on open — don't wait for the next tick.
        manager.checkFilesNow()
        applySnapshots()
    }

    private var directoryHint: String {
        "保存到 \((DownloadSettings.directory.path as NSString).abbreviatingWithTildeInPath)"
    }

    private func prefillFromClipboardIfPossible() {
        guard urlField.stringValue.isEmpty,
              let raw = NSPasteboard.general.string(forType: .string) else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = URL(string: text)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        urlField.stringValue = text
        urlField.currentEditor()?.selectAll(nil)
    }

    func windowWillClose(_ notification: Notification) {
        manager.onUpdate = nil
        DispatchQueue.main.async { [weak self] in
            self?.onClosed?()
        }
    }

    // MARK: Layout

    private func buildLayout(in content: NSView) {
        urlField.translatesAutoresizingMaskIntoConstraints = false
        urlField.placeholderString = "粘贴下载链接（http / https）"
        urlField.font = Theme.body()
        // The rounded card is the visual edge; the field itself stays flat so
        // there is no double border / nested bezel.
        urlField.isBordered = false
        urlField.drawsBackground = false
        urlField.focusRingType = .none
        urlField.target = self
        urlField.action = #selector(startClicked)

        linkIcon.translatesAutoresizingMaskIntoConstraints = false
        linkIcon.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        linkIcon.contentTintColor = .secondaryLabelColor
        linkIcon.imageScaling = .scaleProportionallyDown

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.target = self
        addButton.action = #selector(startClicked)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.stringValue = directoryHint

        tabControl.translatesAutoresizingMaskIntoConstraints = false
        tabControl.segmentStyle = .rounded
        tabControl.selectedSegment = DownloadTab.active.rawValue
        tabControl.target = self
        tabControl.action = #selector(tabChanged)

        selectAllCheckbox.translatesAutoresizingMaskIntoConstraints = false
        selectAllCheckbox.controlSize = .small
        selectAllCheckbox.target = self
        selectAllCheckbox.action = #selector(selectAllClicked)
        selectAllCheckbox.allowsMixedState = true

        for button in [invertButton, deleteSelectedButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.controlSize = .small
            button.font = .systemFont(ofSize: 12)
            button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        }
        selectAllCheckbox.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        invertButton.target = self
        invertButton.action = #selector(invertClicked)
        deleteSelectedButton.target = self
        deleteSelectedButton.action = #selector(deleteSelectedClicked)
        deleteSelectedButton.isEnabled = false

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.font = Theme.body()
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byWordWrapping

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 10
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(rowsStack)
        scrollView.documentView = documentView

        // Two anchored groups instead of a spacer inside one stack: an
        // NSStackView's default .gravityAreas distribution packs its arranged
        // views together instead of spreading them, which left 删除所选 glued
        // to 反选 on wide windows.
        let selectionLeft = NSStackView(views: [selectAllCheckbox, invertButton])
        selectionLeft.orientation = .horizontal
        selectionLeft.alignment = .centerY
        selectionLeft.spacing = 10
        selectionLeft.translatesAutoresizingMaskIntoConstraints = false

        inputCard.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(inputCard)
        inputCard.addSubview(linkIcon)
        inputCard.addSubview(urlField)
        inputCard.addSubview(addButton)
        content.addSubview(messageLabel)
        content.addSubview(tabControl)
        content.addSubview(selectionLeft)
        content.addSubview(deleteSelectedButton)
        content.addSubview(scrollView)
        content.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            inputCard.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            inputCard.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            inputCard.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            inputCard.heightAnchor.constraint(equalToConstant: 52),

            linkIcon.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 12),
            linkIcon.centerYAnchor.constraint(equalTo: inputCard.centerYAnchor),
            linkIcon.widthAnchor.constraint(equalToConstant: 16),
            linkIcon.heightAnchor.constraint(equalToConstant: 16),

            urlField.leadingAnchor.constraint(equalTo: linkIcon.trailingAnchor, constant: 8),
            urlField.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -12),
            urlField.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 12),
            urlField.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -12),

            addButton.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -12),
            addButton.centerYAnchor.constraint(equalTo: inputCard.centerYAnchor),

            messageLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor,
                                                   constant: -20),
            messageLabel.topAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: 8),

            tabControl.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            tabControl.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 18),

            selectionLeft.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            selectionLeft.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 12),
            selectionLeft.trailingAnchor.constraint(lessThanOrEqualTo: deleteSelectedButton.leadingAnchor,
                                                    constant: -10),

            deleteSelectedButton.trailingAnchor.constraint(equalTo: content.trailingAnchor,
                                                           constant: -20),
            deleteSelectedButton.centerYAnchor.constraint(equalTo: selectionLeft.centerYAnchor),

            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            scrollView.topAnchor.constraint(equalTo: selectionLeft.bottomAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),

            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            // Cards keep a small inset inside the scroll area: flush cards read
            // as glued to the window edge and the overlay scroller sat on top
            // of the right border.
            rowsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 6),
            rowsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -6),
            rowsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 2),
            rowsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor,
                                                constant: 20),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor,
                                                 constant: -20),
        ])
    }

    // MARK: Rows

    private func applySnapshots() {
        let tab = DownloadTab(rawValue: tabControl.selectedSegment) ?? .active
        // Only the selected tab's records have rows; switching tabs drops the
        // other rows (removeFromSuperview on the stale ids below) and rebuilds.
        let records = manager.records.filter { tab.contains($0.state) }
        visibleRecords = records
        let ids = Set(records.map(\.id))
        for (id, row) in rows where !ids.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        // Selections never survive a tab switch or a row leaving the list.
        selectedIDs.formIntersection(ids)

        for record in records {
            let row: DownloadRowView
            if let existing = rows[record.id] {
                row = existing
            } else {
                row = DownloadRowView()
                row.onToggle = { [weak self] in self?.toggle(record.id) }
                row.onReveal = { [weak self] in self?.reveal(record.id) }
                row.onDelete = { [weak self] in self?.confirmDelete(record.id) }
                row.onSelect = { [weak self] selected in
                    self?.setSelected(record.id, selected: selected)
                }
                // Add to the stack BEFORE activating the cross-view constraint:
                // activating it between a detached view and the stack throws
                // "no common ancestor" and aborts the whole click handler.
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                rows[record.id] = row
            }
            row.setSelected(selectedIDs.contains(record.id))
            row.update(snapshot: manager.snapshots[record.id],
                       record: record,
                       fileMissing: manager.missingCompletedFiles.contains(record.id))
        }

        emptyLabel.stringValue = tab.emptyText
        emptyLabel.isHidden = !records.isEmpty
        updateSelectionControls()
    }

    // MARK: Selection

    private func setSelected(_ id: UUID, selected: Bool) {
        if selected {
            selectedIDs.insert(id)
        } else {
            selectedIDs.remove(id)
        }
        rows[id]?.setSelected(selected)
        updateSelectionControls()
    }

    private func updateSelectionControls() {
        let visible = Set(visibleRecords.map(\.id))
        let selectedVisible = selectedIDs.intersection(visible)
        if selectedVisible.isEmpty {
            selectAllCheckbox.state = .off
        } else if selectedVisible.count == visible.count {
            selectAllCheckbox.state = .on
        } else {
            selectAllCheckbox.state = .mixed
        }
        deleteSelectedButton.isEnabled = !selectedVisible.isEmpty
        deleteSelectedButton.title = selectedVisible.isEmpty
            ? "删除所选"
            : "删除所选 (\(selectedVisible.count))"
    }

    @objc private func selectAllClicked() {
        let visible = Set(visibleRecords.map(\.id))
        if selectAllCheckbox.state == .on {
            selectedIDs.formUnion(visible)
        } else {
            selectedIDs.subtract(visible)
        }
        for id in visible {
            rows[id]?.setSelected(selectedIDs.contains(id))
        }
        updateSelectionControls()
    }

    @objc private func invertClicked() {
        let visible = Set(visibleRecords.map(\.id))
        selectedIDs.formSymmetricDifference(visible)
        for id in visible {
            rows[id]?.setSelected(selectedIDs.contains(id))
        }
        updateSelectionControls()
    }

    @objc private func deleteSelectedClicked() {
        let ids = selectedIDs.intersection(Set(visibleRecords.map(\.id)))
        guard !ids.isEmpty else { return }
        let completedCount = visibleRecords.filter {
            ids.contains($0.id) && $0.state == .completed
        }.count

        let alert = NSAlert()
        alert.messageText = "删除 \(ids.count) 个下载任务？"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        var removeFileCheckbox: NSButton?
        if completedCount > 0 {
            alert.informativeText = completedCount == ids.count
                ? "仅移除任务记录，已下载的文件默认保留。"
                : "仅移除任务记录；已完成任务的文件默认保留。"
            let checkbox = NSButton(checkboxWithTitle: "同时删除已下载的文件",
                                    target: nil, action: nil)
            checkbox.state = .off
            checkbox.sizeToFit()
            alert.accessoryView = checkbox
            removeFileCheckbox = checkbox
        } else {
            alert.informativeText = "未完成的临时文件会被删除，无法恢复。"
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        selectedIDs.subtract(ids)
        manager.cancelAndRemove(ids: Array(ids),
                                removeCompletedFile: removeFileCheckbox?.state == .on)
    }

    // MARK: Actions

    @objc private func tabChanged() {
        // Selections belong to the visible rows only.
        selectedIDs.removeAll()
        applySnapshots()
    }

    @objc private func startClicked() {
        do {
            try manager.start(urlString: urlField.stringValue)
            urlField.stringValue = ""
            messageLabel.textColor = .secondaryLabelColor
            messageLabel.stringValue = directoryHint
            // A new task starts in 下载中 — jump there so its row is visible
            // even when the user was on another tab.
            tabControl.selectedSegment = DownloadTab.active.rawValue
            applySnapshots()
        } catch {
            messageLabel.textColor = .systemRed
            messageLabel.stringValue = error.localizedDescription
        }
    }

    private func toggle(_ id: UUID) {
        guard let record = manager.records.first(where: { $0.id == id }) else { return }
        switch record.state {
        case .running, .probing, .queued:
            manager.pause(id: id)
        case .paused, .failed:
            manager.resume(id: id)
        case .completed:
            // The ▶ slot doubles as 重新下载 once the file is gone.
            guard manager.missingCompletedFiles.contains(id) else { return }
            manager.restart(id: id)
            tabControl.selectedSegment = DownloadTab.active.rawValue
            applySnapshots()
            messageLabel.textColor = .secondaryLabelColor
            messageLabel.stringValue = "已重新加入下载队列：\(record.fileName)"
        case .verifying:
            break
        }
    }

    private func reveal(_ id: UUID) {
        guard let record = manager.records.first(where: { $0.id == id }) else { return }
        let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
        let file = directory.appendingPathComponent(record.fileName)
        if !record.fileName.isEmpty, FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            NSWorkspace.shared.open(directory)
        }
    }

    private func confirmDelete(_ id: UUID) {
        guard let record = manager.records.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "删除下载任务？"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        var removeFileCheckbox: NSButton?
        if record.state == .completed {
            alert.informativeText = "仅移除这条任务记录，已下载的文件默认保留。"
            let checkbox = NSButton(checkboxWithTitle: "同时删除已下载的文件",
                                    target: nil, action: nil)
            checkbox.state = .off
            checkbox.sizeToFit()
            alert.accessoryView = checkbox
            removeFileCheckbox = checkbox
        } else {
            // Unfinished tasks always drop their .part / .jjdl temp files —
            // leaving them behind would leak disk space with no way to resume.
            alert.informativeText = "未完成的临时文件会被删除，无法恢复。"
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        manager.cancelAndRemove(id: id,
                                removeCompletedFile: removeFileCheckbox?.state == .on)
    }
}
