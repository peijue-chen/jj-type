//
//  DownloadWindowController.swift
//  jj-type
//
//  Download window: a paste-a-link card, three status tabs with live counts,
//  batch selection and the task list. Downloads keep running in
//  DownloadManager after the window is closed; reopening restores the list.
//
//  Visual language follows the market download managers (Motrix / Folx /
//  Downie): one accent color per state, calm neutral surfaces, the percent as
//  the loudest number in a row, and micro-feedback (hover, selection, focus)
//  instead of decorative chrome.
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

/// Window content view accepting dragged links / text. Links dragged from a
/// browser arrive as `.URL` pasteboard items; pasted plain text arrives as
/// `.string`. The controller parses and queues every http(s) link it finds.
final class DownloadDropContentView: NSView {
    var onDropText: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.URL, .string, .fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedText(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedText(from: sender.draggingPasteboard).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let text = droppedText(from: sender.draggingPasteboard)
        guard !text.isEmpty else { return false }
        onDropText?(text)
        return true
    }

    private func droppedText(from pasteboard: NSPasteboard) -> String {
        var lines: [String] = []
        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let value = item.string(forType: .URL) ?? item.string(forType: .string) {
                    lines.append(value)
                }
            }
        }
        if lines.isEmpty, let value = pasteboard.string(forType: .string) {
            lines.append(value)
        }
        let filtered = lines.filter { line in
            !DownloadBatchParser.extractURLs(from: line).isEmpty
        }
        return filtered.joined(separator: "\n")
    }
}

/// Rounded input card around the URL field. The accent border and a soft
/// shadow appear while the field is being edited, so keyboard focus needs no
/// native focus ring (a ring around the bare text looked detached inside the
/// card).
final class DownloadInputCard: NSView {
    var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            needsDisplay = true
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.labelColor
            .withAlphaComponent(isFocused ? 0.065 : 0.045).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (isFocused
            ? Theme.accent.withAlphaComponent(0.55)
            : NSColor.labelColor.withAlphaComponent(0.08)).cgColor
        layer?.shadowColor = Theme.accent.cgColor
        layer?.shadowOpacity = isFocused ? 0.20 : 0
        layer?.shadowRadius = 9
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }
}

final class DownloadProgressBar: NSView {
    var progress: Double = 0 {
        didSet { needsDisplay = true }
    }
    var tint: NSColor = Theme.accent {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 4)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.labelColor.withAlphaComponent(0.10).setFill()
        track.fill()

        let clamped = min(max(progress, 0), 1)
        guard clamped > 0, bounds.width > 0 else { return }
        let width = max(bounds.width * CGFloat(clamped), 4)
        let fillRect = NSRect(x: 0, y: 0, width: min(width, bounds.width), height: bounds.height)
        let fill = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        tint.setFill()
        fill.fill()
    }
}

/// One pill of the custom tab bar. Drawn by hand so the selected pill can use
/// the app's violet instead of the system highlight colour.
final class DownloadTabPill: NSButton {
    let tabIndex: Int
    var onTap: ((Int) -> Void)?
    var isActiveTab = false {
        didSet {
            guard isActiveTab != oldValue else { return }
            restyle()
            needsDisplay = true
        }
    }

    private var displayTitle: String
    private var hovered = false {
        didSet { needsDisplay = true }
    }
    private var hoverTracking: NSTrackingArea?

    init(index: Int, title: String) {
        self.tabIndex = index
        self.displayTitle = title
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        target = self
        action = #selector(tapped)
        translatesAutoresizingMaskIntoConstraints = false
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setDisplayTitle(_ text: String) {
        guard text != displayTitle else { return }
        displayTitle = text
        restyle()
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        // Measured from the attributed title rather than super: a borderless
        // NSButton's cell size is not reliable once the title is attributed.
        let textWidth = ceil(attributedTitle.size().width)
        return NSSize(width: max(textWidth + 24, 40), height: 26)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking {
            removeTrackingArea(hoverTracking)
        }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hovered = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius: CGFloat = 7
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: radius,
                                yRadius: radius)
        if isActiveTab {
            Theme.accent.withAlphaComponent(0.16).setFill()
            path.fill()
        } else if hovered {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            path.fill()
        }
        super.draw(dirtyRect)
    }

    @objc private func tapped() {
        onTap?(tabIndex)
    }

    private func restyle() {
        let font = NSFont.systemFont(ofSize: 12, weight: isActiveTab ? .semibold : .medium)
        let color: NSColor = isActiveTab ? Theme.accent : .secondaryLabelColor
        title = displayTitle
        attributedTitle = NSAttributedString(string: displayTitle, attributes: [
            .font: font,
            .foregroundColor: color,
        ])
        invalidateIntrinsicContentSize()
    }
}

/// Three-pill capsule tab bar carrying live task counts ("下载中 2").
final class DownloadTabBar: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex = 0

    private let titles: [String]
    private var pills: [DownloadTabPill] = []
    private let stack = NSStackView()

    init(titles: [String]) {
        self.titles = titles
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for (index, title) in titles.enumerated() {
            let pill = DownloadTabPill(index: index, title: title)
            pill.onTap = { [weak self] index in self?.select(index, notify: true) }
            stack.addArrangedSubview(pill)
            pills.append(pill)
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        select(0, notify: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 9
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
    }

    func select(_ index: Int, notify: Bool) {
        guard index >= 0, index < pills.count else { return }
        selectedIndex = index
        for (i, pill) in pills.enumerated() {
            pill.isActiveTab = i == index
        }
        if notify {
            onSelect?(index)
        }
    }

    /// Counts are only appended when non-zero; zero tabs keep their bare name.
    func setCounts(_ counts: [Int]) {
        for (index, pill) in pills.enumerated() {
            let count = index < counts.count ? counts[index] : 0
            let name = index < titles.count ? titles[index] : ""
            pill.setDisplayTitle(count > 0 ? "\(name) \(count)" : name)
        }
    }
}

final class DownloadRowView: NSView {
    var onToggle: (() -> Void)?
    var onReveal: (() -> Void)?
    var onDelete: (() -> Void)?
    var onSelect: ((Bool) -> Void)?

    private static let accentColors = [Theme.accentDeep, Theme.accent]
    private static let pausedColors = [
        NSColor(srgbRed: 0.42, green: 0.46, blue: 0.55, alpha: 1),
        NSColor(srgbRed: 0.58, green: 0.62, blue: 0.70, alpha: 1),
    ]
    private static let completedColors = [
        NSColor(srgbRed: 0.13, green: 0.60, blue: 0.38, alpha: 1),
        NSColor(srgbRed: 0.24, green: 0.78, blue: 0.52, alpha: 1),
    ]
    private static let missingColors = [
        NSColor(srgbRed: 0.86, green: 0.47, blue: 0.10, alpha: 1),
        NSColor(srgbRed: 0.97, green: 0.64, blue: 0.22, alpha: 1),
    ]
    private static let failedColors = [
        NSColor(srgbRed: 0.80, green: 0.21, blue: 0.24, alpha: 1),
        NSColor(srgbRed: 0.95, green: 0.40, blue: 0.38, alpha: 1),
    ]

    private let selectionCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let titleLabel = NSTextField(labelWithString: "准备中…")
    private let percentLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let progressBar = DownloadProgressBar()
    private let toggleButton = Theme.iconButton(symbol: "pause.fill", toolTip: "暂停")
    private let revealButton = Theme.iconButton(symbol: "folder", toolTip: "在 Finder 中显示")
    private let deleteButton = Theme.iconButton(symbol: "trash", toolTip: "删除任务")
    private let tile = IconTileView(symbol: "arrow.down",
                                    side: 32,
                                    colors: [Theme.accentDeep, Theme.accent])
    private var hovered = false {
        didSet { needsDisplay = true }
    }
    private var hoverTracking: NSTrackingArea?
    private var selected = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        selectionCheckbox.translatesAutoresizingMaskIntoConstraints = false
        selectionCheckbox.controlSize = .small
        selectionCheckbox.target = self
        selectionCheckbox.action = #selector(selectClicked)
        selectionCheckbox.setAccessibilityLabel("选择任务")

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        // Filenames are long; the label must yield width to the percent and
        // action buttons instead of pushing them off the row ("abc…xyz").
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        percentLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        percentLabel.textColor = .secondaryLabelColor
        percentLabel.alignment = .right
        percentLabel.setContentHuggingPriority(.required, for: .horizontal)
        percentLabel.translatesAutoresizingMaskIntoConstraints = false

        metaLabel.font = Theme.caption()
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.maximumNumberOfLines = 1
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.translatesAutoresizingMaskIntoConstraints = false

        toggleButton.target = self
        toggleButton.action = #selector(toggleClicked)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        deleteButton.target = self
        deleteButton.action = #selector(deleteClicked)

        let actions = NSStackView(views: [toggleButton, revealButton, deleteButton])
        actions.orientation = .horizontal
        actions.spacing = 2
        actions.translatesAutoresizingMaskIntoConstraints = false

        addSubview(selectionCheckbox)
        addSubview(tile)
        addSubview(titleLabel)
        addSubview(percentLabel)
        addSubview(metaLabel)
        addSubview(progressBar)
        addSubview(actions)

        NSLayoutConstraint.activate([
            selectionCheckbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            selectionCheckbox.centerYAnchor.constraint(equalTo: tile.centerYAnchor),

            tile.leadingAnchor.constraint(equalTo: selectionCheckbox.trailingAnchor, constant: 10),
            tile.topAnchor.constraint(equalTo: topAnchor, constant: 12),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actions.topAnchor.constraint(equalTo: topAnchor, constant: 8),

            percentLabel.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -10),
            percentLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            percentLabel.widthAnchor.constraint(equalToConstant: 46),

            titleLabel.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            titleLabel.trailingAnchor.constraint(equalTo: percentLabel.leadingAnchor, constant: -8),

            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),

            progressBar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            progressBar.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 7),
            progressBar.heightAnchor.constraint(equalToConstant: 4),
            progressBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        selectionCheckbox.state = selected ? .on : .off
        guard selected != self.selected else { return }
        self.selected = selected
        needsDisplay = true
    }

    @objc private func selectClicked() {
        needsDisplay = true
        onSelect?(selectionCheckbox.state == .on)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 12
        if selected {
            layer?.backgroundColor = Theme.accent.withAlphaComponent(0.07).cgColor
            layer?.borderColor = Theme.accent.withAlphaComponent(0.32).cgColor
        } else {
            layer?.backgroundColor = NSColor.labelColor
                .withAlphaComponent(hovered ? 0.065 : 0.04).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        }
        layer?.borderWidth = 1
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking {
            removeTrackingArea(hoverTracking)
        }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hovered = false
    }

    private func appearance(for state: DownloadState,
                            fileMissing: Bool) -> (symbol: String, colors: [NSColor], tint: NSColor) {
        switch state {
        case .completed:
            if fileMissing {
                return ("arrow.clockwise", Self.missingColors, .systemOrange)
            }
            return ("checkmark", Self.completedColors, .systemGreen)
        case .paused:
            return ("pause.fill", Self.pausedColors, Theme.accent.withAlphaComponent(0.45))
        case .failed:
            return ("exclamationmark", Self.failedColors,
                    NSColor.systemRed.withAlphaComponent(0.55))
        case .verifying:
            return ("checkmark.seal", Self.accentColors, Theme.accent)
        case .queued, .probing:
            return ("arrow.down", Self.accentColors, Theme.accent.withAlphaComponent(0.35))
        case .running:
            return ("arrow.down", Self.accentColors, Theme.accent)
        }
    }

    func update(snapshot: DownloadSnapshot?, record: DownloadRecord, fileMissing: Bool) {
        let state = snapshot?.state ?? record.state
        let name = snapshot?.fileName ?? record.fileName
        titleLabel.stringValue = name.isEmpty ? "正在探测链接…" : name
        titleLabel.toolTip = name.isEmpty
            ? nil
            : (record.directoryPath as NSString).appendingPathComponent(name)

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

        let look = appearance(for: state, fileMissing: fileMissing)
        tile.update(symbol: look.symbol, colors: look.colors)
        progressBar.tint = look.tint

        switch state {
        case .running, .paused:
            percentLabel.stringValue = progress > 0
                ? "\(Int((progress * 100).rounded()))%"
                : ""
        case .queued, .probing, .verifying, .completed, .failed:
            percentLabel.stringValue = ""
        }
        percentLabel.textColor = state == .running ? Theme.accent : .secondaryLabelColor

        var metaColor: NSColor = .secondaryLabelColor
        switch state {
        case .queued:
            metaLabel.stringValue = "准备中…"
        case .probing:
            metaLabel.stringValue = "正在探测链接…"
        case .running:
            if isHLS {
                metaLabel.stringValue = "\(finishedPieces)/\(pieceCount) 段 · "
                    + DownloadFormat.speed(speed)
                    + " · \(DownloadFormat.bytes(done))"
            } else {
                var text = DownloadFormat.speed(speed)
                // Keep the file size visible at all times: speed and ETA alone
                // answer "how fast", not "how big is this download".
                if total > 0 {
                    text += " · \(DownloadFormat.bytes(done)) / \(DownloadFormat.bytes(total))"
                }
                if let eta = DownloadFormat.eta(remaining: max(0, total - done), speed: speed) {
                    text += " · 剩余 \(eta)"
                }
                if connectionCount > 1 {
                    text += " · \(connectionCount) 连接"
                }
                metaLabel.stringValue = text
            }
        case .paused:
            if isHLS {
                metaLabel.stringValue = "已暂停 · \(finishedPieces)/\(pieceCount) 段 · "
                    + DownloadFormat.bytes(done)
            } else {
                metaLabel.stringValue = "已暂停 · \(DownloadFormat.bytes(done)) / "
                    + DownloadFormat.bytes(total)
            }
        case .verifying:
            metaLabel.stringValue = "正在校验并保存…"
        case .completed:
            if fileMissing {
                metaLabel.stringValue = "文件已被删除 · 可重新下载"
                metaColor = .systemOrange
            } else {
                metaLabel.stringValue = "已完成 · \(DownloadFormat.bytes(total))"
            }
        case .failed:
            metaLabel.stringValue = record.errorText ?? snapshot?.errorText ?? "下载失败"
            metaColor = .systemRed
        }
        metaLabel.textColor = metaColor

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
    private let linkTile = IconTileView(symbol: "link",
                                        side: 24,
                                        colors: [Theme.accentDeep, Theme.accent])
    private let messageLabel = Theme.hint("")
    private let statsLabel = NSTextField(labelWithString: "")
    private let scrollView = NSScrollView()
    private let rowsStack = NSStackView()
    private let documentView = DownloadFlippedContainer()
    private let emptyStack = NSStackView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "暂无下载任务")
    private let emptyHintLabel = NSTextField(labelWithString: "粘贴一个 http/https 链接开始下载")
    private let tabBar = DownloadTabBar(titles: ["下载中", "已暂停", "已完成"])
    private let selectAllCheckbox = NSButton(checkboxWithTitle: "全选", target: nil, action: nil)
    private let invertButton = NSButton(title: "反选", target: nil, action: nil)
    private let resumeSelectedButton = NSButton(title: "下载所选", target: nil, action: nil)
    private let pauseSelectedButton = NSButton(title: "暂停所选", target: nil, action: nil)
    private let deleteSelectedButton = NSButton(title: "删除所选", target: nil, action: nil)
    private var rows: [UUID: DownloadRowView] = [:]
    /// Ids ticked in the current tab. Cleared on tab switch so a hidden row can
    /// never be deleted by accident.
    private var selectedIDs: Set<UUID> = []
    private var visibleRecords: [DownloadRecord] = []
    private var selectedTab: DownloadTab = .active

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
    }

    convenience init() {
        let content = DownloadDropContentView(frame: NSRect(x: 0, y: 0, width: 720, height: 560))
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
        window.minSize = NSSize(width: 620, height: 420)
        // v2: the redesigned layout deserves a fresh centered frame instead of
        // inheriting the narrower M1 window size.
        if !window.setFrameUsingName("jjtype.downloadWindow.v2") {
            window.center()
        }
        window.setFrameAutosaveName("jjtype.downloadWindow.v2")

        self.init(window: window)
        window.delegate = self
        window.contentView = content
        buildLayout(in: content)
        content.onDropText = { [weak self] text in
            self?.enqueue(linksFrom: text)
        }
    }

    // MARK: Public API

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(urlField)
        inputCard.isFocused = true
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

    private func makeTextButton(_ title: String, symbol: String? = nil) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.focusRingType = .none
        button.translatesAutoresizingMaskIntoConstraints = false
        if let symbol,
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            button.image = image
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
        }
        return button
    }

    private func styleTextButton(_ button: NSButton, title: String, color: NSColor) {
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color,
        ])
        button.contentTintColor = color
    }

    private func buildLayout(in content: NSView) {
        urlField.translatesAutoresizingMaskIntoConstraints = false
        urlField.placeholderString = "粘贴一个或多个下载链接（http / https），或直接拖入链接"
        urlField.font = Theme.body()
        // The rounded card is the visual edge; the field itself stays flat so
        // there is no double border / nested bezel.
        urlField.isBordered = false
        urlField.drawsBackground = false
        urlField.focusRingType = .none
        urlField.delegate = self
        urlField.target = self
        urlField.action = #selector(startClicked)

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.target = self
        addButton.action = #selector(startClicked)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.stringValue = directoryHint

        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.alignment = .right
        statsLabel.maximumNumberOfLines = 1
        statsLabel.setContentHuggingPriority(.required, for: .horizontal)
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        statsLabel.translatesAutoresizingMaskIntoConstraints = false

        tabBar.onSelect = { [weak self] index in self?.tabChanged(index) }

        selectAllCheckbox.translatesAutoresizingMaskIntoConstraints = false
        selectAllCheckbox.controlSize = .small
        selectAllCheckbox.font = .systemFont(ofSize: 12)
        selectAllCheckbox.target = self
        selectAllCheckbox.action = #selector(selectAllClicked)
        selectAllCheckbox.allowsMixedState = true

        // These three are Auto Layout participants (stack-arranged).
        // Leaving translatesAutoresizingMaskIntoConstraints on installs frame
        // constraints of their zero-size frames, which fight the anchors and
        // let NSWindow "solve" the conflict by collapsing to ~100 pt wide.
        invertButton.translatesAutoresizingMaskIntoConstraints = false
        resumeSelectedButton.translatesAutoresizingMaskIntoConstraints = false
        pauseSelectedButton.translatesAutoresizingMaskIntoConstraints = false
        deleteSelectedButton.translatesAutoresizingMaskIntoConstraints = false
        invertButton.target = self
        invertButton.action = #selector(invertClicked)
        resumeSelectedButton.target = self
        resumeSelectedButton.action = #selector(resumeSelectedClicked)
        resumeSelectedButton.toolTip = "继续下载（或重新下载文件已删除的已完成任务）"
        pauseSelectedButton.target = self
        pauseSelectedButton.action = #selector(pauseSelectedClicked)
        pauseSelectedButton.toolTip = "暂停所选下载任务"
        deleteSelectedButton.target = self
        deleteSelectedButton.action = #selector(deleteSelectedClicked)
        deleteSelectedButton.toolTip = "删除所选任务"
        styleTextButton(invertButton, title: "反选", color: .secondaryLabelColor)
        for button in [resumeSelectedButton, pauseSelectedButton, deleteSelectedButton] {
            styleTextButton(button, title: button.title,
                            color: .secondaryLabelColor.withAlphaComponent(0.4))
            button.isEnabled = false
        }

        let selectionLeft = NSStackView(views: [selectAllCheckbox, invertButton])
        selectionLeft.orientation = .horizontal
        selectionLeft.alignment = .centerY
        selectionLeft.spacing = 12
        selectionLeft.translatesAutoresizingMaskIntoConstraints = false

        let actionsRight = NSStackView(views: [resumeSelectedButton,
                                               pauseSelectedButton,
                                               deleteSelectedButton])
        actionsRight.orientation = .horizontal
        actionsRight.alignment = .centerY
        actionsRight.spacing = 16
        actionsRight.translatesAutoresizingMaskIntoConstraints = false

        emptyIconView.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 40, weight: .regular)
        emptyIconView.image = NSImage(systemSymbolName: "arrow.down.circle",
                                      accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        emptyIconView.contentTintColor = NSColor.secondaryLabelColor.withAlphaComponent(0.35)
        emptyIconView.imageScaling = .scaleProportionallyDown

        emptyTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        emptyTitleLabel.textColor = .secondaryLabelColor
        emptyTitleLabel.alignment = .center

        emptyHintLabel.font = Theme.caption()
        emptyHintLabel.textColor = .tertiaryLabelColor
        emptyHintLabel.alignment = .center
        emptyHintLabel.maximumNumberOfLines = 1

        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStack.addArrangedSubview(emptyIconView)
        emptyStack.addArrangedSubview(emptyTitleLabel)
        emptyStack.addArrangedSubview(emptyHintLabel)
        emptyStack.setCustomSpacing(10, after: emptyIconView)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 8
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(rowsStack)
        scrollView.documentView = documentView

        inputCard.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(inputCard)
        inputCard.addSubview(linkTile)
        inputCard.addSubview(urlField)
        inputCard.addSubview(addButton)
        content.addSubview(messageLabel)
        content.addSubview(statsLabel)
        content.addSubview(tabBar)
        content.addSubview(selectionLeft)
        content.addSubview(actionsRight)
        content.addSubview(scrollView)
        content.addSubview(emptyStack)

        NSLayoutConstraint.activate([
            inputCard.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            inputCard.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            inputCard.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            inputCard.heightAnchor.constraint(equalToConstant: 56),

            linkTile.leadingAnchor.constraint(equalTo: inputCard.leadingAnchor, constant: 14),
            linkTile.centerYAnchor.constraint(equalTo: inputCard.centerYAnchor),

            urlField.leadingAnchor.constraint(equalTo: linkTile.trailingAnchor, constant: 10),
            urlField.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -12),
            urlField.topAnchor.constraint(equalTo: inputCard.topAnchor, constant: 16),
            urlField.bottomAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: -16),

            addButton.trailingAnchor.constraint(equalTo: inputCard.trailingAnchor, constant: -10),
            addButton.centerYAnchor.constraint(equalTo: inputCard.centerYAnchor),

            messageLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 26),
            messageLabel.topAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: 9),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: statsLabel.leadingAnchor,
                                                   constant: -12),

            statsLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            statsLabel.centerYAnchor.constraint(equalTo: messageLabel.centerYAnchor),

            tabBar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            tabBar.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 16),
            tabBar.heightAnchor.constraint(equalToConstant: 34),

            selectionLeft.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            selectionLeft.topAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: 12),
            selectionLeft.trailingAnchor.constraint(lessThanOrEqualTo: actionsRight.leadingAnchor,
                                                    constant: -10),

            actionsRight.trailingAnchor.constraint(equalTo: content.trailingAnchor,
                                                   constant: -24),
            actionsRight.centerYAnchor.constraint(equalTo: selectionLeft.centerYAnchor),

            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            scrollView.topAnchor.constraint(equalTo: selectionLeft.bottomAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),

            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            rowsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            rowsStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 2),
            rowsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            emptyStack.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: scrollView.leadingAnchor,
                                                constant: 20),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor,
                                                 constant: -20),
        ])
    }

    // MARK: Rows

    private func applySnapshots() {
        let tab = selectedTab
        let allRecords = manager.records
        // Newest task first. The manager appends, and re-downloading bumps
        // createdAt, so sort by creation date instead of the raw array order.
        let records = allRecords
            .enumerated()
            .filter { tab.contains($0.element.state) }
            .sorted { lhs, rhs in
                lhs.element.createdAt != rhs.element.createdAt
                    ? lhs.element.createdAt > rhs.element.createdAt
                    : lhs.offset < rhs.offset
            }
            .map(\.element)
        visibleRecords = records
        let ids = Set(records.map(\.id))
        // Only the selected tab's records have rows; switching tabs drops the
        // other rows (removeFromSuperview on the stale ids below) and rebuilds.
        for (id, row) in rows where !ids.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        // Selections never survive a tab switch or a row leaving the list.
        selectedIDs.formIntersection(ids)

        for (index, record) in records.enumerated() {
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
                // Insert by display index so brand-new tasks land on top.
                rowsStack.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                rows[record.id] = row
            }
            row.setSelected(selectedIDs.contains(record.id))
            row.update(snapshot: manager.snapshots[record.id],
                       record: record,
                       fileMissing: manager.missingCompletedFiles.contains(record.id))
        }

        tabBar.setCounts([
            allRecords.filter { DownloadTab.active.contains($0.state) }.count,
            allRecords.filter { DownloadTab.paused.contains($0.state) }.count,
            allRecords.filter { DownloadTab.completed.contains($0.state) }.count,
        ])

        // Global speed in the hint row: the one number a downloader should
        // never make the user add up from rows.
        let running = manager.snapshots.values.filter { $0.state == .running }
        let totalSpeed = running.reduce(0.0) { $0 + $1.bytesPerSecond }
        if totalSpeed >= 1 {
            statsLabel.stringValue = running.count > 1
                ? "\(running.count) 个任务 · 总速度 \(DownloadFormat.speed(totalSpeed))"
                : "总速度 \(DownloadFormat.speed(totalSpeed))"
        } else {
            statsLabel.stringValue = ""
        }

        switch tab {
        case .active:
            emptyTitleLabel.stringValue = "暂无下载任务"
            emptyHintLabel.stringValue = "粘贴一个或多个 http/https 链接，或把链接拖进窗口"
        case .paused:
            emptyTitleLabel.stringValue = "没有已暂停的任务"
            emptyHintLabel.stringValue = "暂停或失败的任务会显示在这里"
        case .completed:
            emptyTitleLabel.stringValue = "还没有完成的下载"
            emptyHintLabel.stringValue = "下载完成后可以在这里找到文件"
        }
        emptyStack.isHidden = !records.isEmpty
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
        let dim = NSColor.secondaryLabelColor.withAlphaComponent(0.4)
        let hasVisible = !visible.isEmpty
        selectAllCheckbox.isEnabled = hasVisible
        invertButton.isEnabled = hasVisible
        styleTextButton(invertButton, title: "反选",
                        color: hasVisible ? .secondaryLabelColor : dim)

        let canDelete = !selectedVisible.isEmpty
        deleteSelectedButton.isEnabled = canDelete
        let title = canDelete ? "删除所选 (\(selectedVisible.count))" : "删除所选"
        styleTextButton(deleteSelectedButton, title: title,
                        color: canDelete ? .secondaryLabelColor : dim)

        // Batch download / pause act only on the selected rows that support
        // that action; the count on the title says how many that is, so a
        // selection full of running tasks never looks like 下载所选 does
        // nothing for no reason.
        let selectedRecords = visibleRecords.filter { selectedVisible.contains($0.id) }
        styleBatchButton(resumeSelectedButton, base: "下载所选",
                         count: selectedRecords.filter(isResumable).count, dim: dim)
        styleBatchButton(pauseSelectedButton, base: "暂停所选",
                         count: selectedRecords.filter(isPausable).count, dim: dim)
    }

    private func styleBatchButton(_ button: NSButton, base: String, count: Int, dim: NSColor) {
        button.isEnabled = count > 0
        styleTextButton(button, title: count > 0 ? "\(base) (\(count))" : base,
                        color: count > 0 ? .secondaryLabelColor : dim)
    }

    /// ▶ in batch form: paused / failed tasks continue, completed tasks whose
    /// file was removed restart (same rule as the row's own ▶ slot).
    private func isResumable(_ record: DownloadRecord) -> Bool {
        switch record.state {
        case .paused, .failed:
            return true
        case .completed:
            return manager.missingCompletedFiles.contains(record.id)
        default:
            return false
        }
    }

    private func isPausable(_ record: DownloadRecord) -> Bool {
        switch record.state {
        case .queued, .probing, .running:
            return true
        default:
            return false
        }
    }

    @objc private func selectAllClicked() {
        let visible = Set(visibleRecords.map(\.id))
        guard !visible.isEmpty else { return }
        // Decide from the selection BEFORE the click, not from the checkbox's
        // post-click state: an allowsMixedState checkbox cycles
        // off → mixed → on, so the first click from "nothing selected" lands on
        // .mixed and state-based logic would read it as a deselect.
        let selectedVisible = selectedIDs.intersection(visible)
        if selectedVisible.count == visible.count {
            selectedIDs.subtract(visible)
        } else {
            selectedIDs.formUnion(visible)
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

    @objc private func resumeSelectedClicked() {
        let ids = selectedIDs.intersection(Set(visibleRecords.map(\.id)))
        let targets = visibleRecords.filter { ids.contains($0.id) && isResumable($0) }
        guard !targets.isEmpty else { return }
        var restarted = 0
        for record in targets {
            if record.state == .completed {
                manager.restart(id: record.id)
                restarted += 1
            } else {
                manager.resume(id: record.id)
            }
        }
        selectedIDs.subtract(ids)
        if restarted > 0 {
            // A restarted task lives in 下载中 now; jump there like the row's
            // own ▶ does, so the new download is visible.
            messageLabel.textColor = .secondaryLabelColor
            messageLabel.stringValue = "已重新加入下载队列：\(restarted) 个任务"
            selectTab(.active)
        } else {
            applySnapshots()
        }
    }

    @objc private func pauseSelectedClicked() {
        let ids = selectedIDs.intersection(Set(visibleRecords.map(\.id)))
        let targets = visibleRecords.filter { ids.contains($0.id) && isPausable($0) }
        guard !targets.isEmpty else { return }
        for record in targets {
            manager.pause(id: record.id)
        }
        selectedIDs.subtract(ids)
        applySnapshots()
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

    private func tabChanged(_ index: Int) {
        let tab = DownloadTab(rawValue: index) ?? .active
        let switched = tab != selectedTab
        selectedTab = tab
        // Selections belong to the visible rows only. Re-clicking the active
        // tab is not a switch and must not silently drop the current selection.
        if switched {
            selectedIDs.removeAll()
        }
        applySnapshots()
    }

    private func selectTab(_ tab: DownloadTab) {
        selectedTab = tab
        tabBar.select(tab.rawValue, notify: false)
        selectedIDs.removeAll()
        applySnapshots()
    }

    @objc private func startClicked() {
        let raw = urlField.stringValue
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messageLabel.textColor = .systemRed
            messageLabel.stringValue = "请输入下载链接"
            return
        }
        if enqueue(linksFrom: raw) {
            urlField.stringValue = ""
        }
    }

    /// Adds every http(s) link found in `text`. Returns true when at least one
    /// task was queued (so the caller clears the input field).
    @discardableResult
    private func enqueue(linksFrom text: String) -> Bool {
        let urls = DownloadBatchParser.extractURLs(from: text)
        guard !urls.isEmpty else {
            messageLabel.textColor = .systemRed
            messageLabel.stringValue = "未找到有效的 http/https 链接"
            return false
        }
        var added = 0
        var failures: [String] = []
        for url in urls {
            do {
                try manager.start(urlString: url)
                added += 1
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        if added > 0 {
            messageLabel.textColor = .secondaryLabelColor
            if failures.isEmpty {
                messageLabel.stringValue = added == 1
                    ? directoryHint
                    : "已添加 \(added) 个下载任务 · \(directoryHint)"
            } else {
                messageLabel.stringValue = "已添加 \(added) 个任务，\(failures.count) 个未添加：\(failures[0])"
            }
            selectTab(.active)
            return true
        }
        messageLabel.textColor = .systemRed
        messageLabel.stringValue = failures.first ?? "未找到有效的 http/https 链接"
        return false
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
            selectTab(.active)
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

// MARK: - URL field focus

extension DownloadWindowController: NSTextFieldDelegate {
    func controlTextDidBeginEditing(_ obj: Notification) {
        inputCard.isFocused = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        inputCard.isFocused = false
    }
}
