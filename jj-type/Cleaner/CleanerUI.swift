//
//  CleanerUI.swift
//  jj-type
//
//  Shared building blocks for the cleaner window: size formatting, Finder
//  icon resolution with a symbol fallback, the detail panel (path, hint, AI
//  advice), the group card with its selectable rows and the result banner.
//  All colours come from Theme so light and dark both work.
//

import AppKit

// MARK: - Formatting

enum CleanerFormat {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        // KB included on purpose: a log folder of 400 KB used to render as
        // "0 MB", which read like a scan bug.
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter
    }()

    static func size(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        return formatter.string(fromByteCount: bytes)
    }

    /// One shared formatter: this ran per visible row, and building a
    /// `DateFormatter` (locale + ICU data) per call is genuinely expensive.
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func date(_ date: Date?) -> String {
        guard let date else { return "—" }
        return dayFormatter.string(from: date)
    }

    static func count(_ value: Int) -> String {
        "\(value) 项"
    }

    /// "3 天前 / 5 个月前 / 从未访问" for the detail panel.
    static func relative(_ date: Date?) -> String {
        guard let date else { return "未知" }
        let seconds = Date().timeIntervalSince(date)
        let days = Int(seconds / 86_400)
        if days <= 0 { return "今天" }
        if days == 1 { return "昨天" }
        if days < 31 { return "\(days) 天前" }
        let months = days / 30
        if months < 12 { return "\(months) 个月前" }
        return "\(months / 12) 年前"
    }

    /// `~`-abbreviated path, used everywhere a path is displayed.
    static func path(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

// MARK: - Icons

/// Finder icons (the app's real icon, a document's icon …) with an SF Symbol
/// fallback. Cached because a 1000-row table asks for the same icon many times.
@MainActor
enum CleanerIcons {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(for url: URL, kind: CleanItemKind, side: CGFloat) -> NSImage? {
        let key = "v3:\(url.path)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let source = NSWorkspace.shared.icon(forFile: url.path)
        guard source.size.width > 0 else { return symbol(for: kind) }
        // Do NOT touch `source.size` and do NOT re-render into a bitmap: the
        // NSWorkspace icon is a shared multi-resolution image, and resizing
        // it left it with no drawable representation — the app list showed
        // empty icon slots. The image view scales the original instead, which
        // also stays crisp on Retina (16/32/128/256/512 px reps are all there).
        _ = side
        cache.setObject(source, forKey: key)
        return source
    }

    static func symbol(for kind: CleanItemKind) -> NSImage? {
        let key = "symbol:\(kind.rawValue)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

}

// MARK: - Disk usage

/// Startup-disk capacity, read from the filesystem (no `df` subprocess).
nonisolated enum CleanerDisk {
    static func usage() -> (total: Int64, free: Int64)? {
        guard let attributes = try? FileManager.default
            .attributesOfFileSystem(forPath: NSHomeDirectory()),
              let total = attributes[.systemSize] as? Int64,
              let free = attributes[.systemFreeSize] as? Int64,
              total > 0 else { return nil }
        return (total, free)
    }

    /// "Macintosh HD" or whatever the boot volume is called.
    static var volumeName: String {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        return (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "Macintosh HD"
    }
}

/// Sidebar footer: volume name, a used/free bar and the free-space figure.
/// Gives the window a "this is about your disk" anchor, the way CleanMyMac's
/// always-visible capacity widget does.
@MainActor
final class CleanerDiskUsageView: NSView {

    private let nameLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")
    private let bar = CleanerCapacityBar()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        valueLabel.font = Theme.caption()
        valueLabel.textColor = .tertiaryLabelColor
        valueLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [nameLabel, valueLabel, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh() {
        nameLabel.stringValue = CleanerDisk.volumeName
        guard let usage = CleanerDisk.usage() else {
            valueLabel.stringValue = "无法读取磁盘容量"
            bar.fraction = 0
            return
        }
        bar.fraction = usage.total > 0 ? CGFloat(usage.total - usage.free) / CGFloat(usage.total) : 0
        valueLabel.stringValue = "可用 \(CleanerFormat.size(usage.free)) / "
            + CleanerFormat.size(usage.total)
    }
}

/// Thin rounded capacity bar; uses Theme.accent and turns amber when the disk
/// is nearly full, so it conveys state at a glance.
@MainActor
final class CleanerCapacityBar: NSView {
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 6) }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()

        let width = bounds.width * max(0, min(1, fraction))
        guard width > 1 else { return }
        let color = fraction > 0.9 ? NSColor.systemOrange : Theme.accent
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height),
                     xRadius: radius, yRadius: radius).fill()
    }
}

/// Sidebar header: brand mark + product name, separating the nav list from the
/// window chrome above it.
func makeCleanerSidebarHeader() -> NSView {
    let tile = IconTileView(symbol: "sparkles", side: 26, colors: [Theme.accent, Theme.accentDeep])
    let title = NSTextField(labelWithString: "JJType 清理")
    title.font = .systemFont(ofSize: 13, weight: .semibold)
    let subtitle = NSTextField(labelWithString: "释放空间，一目了然")
    subtitle.font = Theme.caption()
    subtitle.textColor = .tertiaryLabelColor

    let text = NSStackView(views: [title, subtitle])
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 1

    let row = NSStackView(views: [tile, text])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 9
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}

// MARK: - Page header

/// Title + one-line description shown at the top of every cleaner page.
func makeCleanerHeader(title: String, subtitle: String) -> NSView {
    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = Theme.pageTitle()
    titleLabel.textColor = .labelColor

    let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
    subtitleLabel.font = Theme.caption()
    subtitleLabel.textColor = .secondaryLabelColor
    subtitleLabel.maximumNumberOfLines = 2

    let stack = NSStackView(views: [titleLabel, subtitleLabel])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    stack.translatesAutoresizingMaskIntoConstraints = false
    return stack
}

// MARK: - Advice cache

/// Bounded path → advice map. A 1000-file scan must not pin an answer for
/// every row it ever visited, so the oldest entries are evicted first.
@MainActor
final class CleanerAdviceCache {
    private var storage: [String: CleanerAdviceInfo] = [:]
    private var order: [String] = []

    subscript(path: String) -> CleanerAdviceInfo? {
        get { storage[path] }
        set {
            if storage[path] == nil { order.append(path) }
            storage[path] = newValue
            while order.count > 200 {
                let oldest = order.removeFirst()
                storage.removeValue(forKey: oldest)
            }
        }
    }
}

// MARK: - Detail panel

/// Everything the user needs to understand ONE scanned item before deleting
/// it: where it lives, why it exists, when it was last touched, and (when a
/// provider is configured) an AI second opinion. Opened by clicking a row.
@MainActor
final class CleanerDetailPanel: NSView {

    /// Reports the AI verdict so the page can adjust the selection (a "建议保留"
    /// item is unchecked, so the user must opt back in explicitly).
    var onAdviceChange: ((UUID, CleanerAdviceInfo) -> Void)?
    /// Fired when the panel's height changes (the advice text arrives later),
    /// so the page can scroll the inspected row back into view.
    var onLayoutChanged: (() -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let pathField = NSTextField(labelWithString: "")
    private let revealButton = Theme.button("在 Finder 中显示", symbol: "folder")
    private let openButton = Theme.button("打开", symbol: "arrow.up.forward.app")
    private let adviceBox = NSStackView()
    private let adviceIcon = NSImageView()
    private let adviceTitle = NSTextField(labelWithString: "")
    private let adviceBody = NSTextField(wrappingLabelWithString: "")
    private let adviceSpinner = NSProgressIndicator()

    private var item: CleanItem?
    private var adviceTask: Task<Void, Never>?
    /// True once an advice request was actually issued — lets the panel say
    /// "failed" instead of silently hiding the row.
    private var hasAttemptedAdvice = false
    /// Advice is fetched once per item; a second visit reuses it.
    private static var adviceCache = CleanerAdviceCache()

    init(width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        // Belt and braces: NSView does NOT clip subviews, so any content that
        // ever exceeds the panel's bounds would paint straight over the list
        // below it (the "AI 框挡住最后一行" report).
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        build(width: width)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = Theme.cornerRadius
        layer?.backgroundColor = Theme.accent.withAlphaComponent(0.07).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = Theme.accent.withAlphaComponent(0.18).cgColor
    }

    // MARK: Build

    private func build(width: CGFloat) {
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 30),
            iconView.heightAnchor.constraint(equalToConstant: 30),
        ])

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingMiddle

        metaLabel.font = Theme.caption()
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [titleLabel, metaLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2

        let header = NSStackView(views: [iconView, titleStack])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        hintLabel.font = Theme.body()
        hintLabel.textColor = .labelColor
        // Line-bounded instead of height-capped: a hard height cap made
        // NSTextField compress and OVERLAP its lines.
        hintLabel.maximumNumberOfLines = 2

        pathField.font = Theme.mono()
        pathField.textColor = .secondaryLabelColor
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.isSelectable = true
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.toolTip = "点击「在 Finder 中显示」定位到该位置"

        revealButton.bezelStyle = .inline
        revealButton.target = self
        revealButton.action = #selector(reveal)
        openButton.bezelStyle = .inline
        openButton.target = self
        openButton.action = #selector(openItem)

        let pathRow = NSStackView(views: [pathField, revealButton, openButton])
        pathRow.orientation = .horizontal
        pathRow.alignment = .centerY
        pathRow.spacing = 6

        adviceIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            adviceIcon.widthAnchor.constraint(equalToConstant: 14),
            adviceIcon.heightAnchor.constraint(equalToConstant: 14),
        ])
        adviceTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        adviceBody.font = Theme.caption()
        adviceBody.textColor = .secondaryLabelColor
        adviceBody.maximumNumberOfLines = 4

        adviceSpinner.style = .spinning
        adviceSpinner.controlSize = .small
        adviceSpinner.isDisplayedWhenStopped = false

        let adviceHeader = NSStackView(views: [adviceIcon, adviceTitle, adviceSpinner])
        adviceHeader.orientation = .horizontal
        adviceHeader.alignment = .centerY
        adviceHeader.spacing = 6

        adviceBox.orientation = .vertical
        adviceBox.alignment = .leading
        adviceBox.spacing = 4
        adviceBox.addArrangedSubview(adviceHeader)
        adviceBox.addArrangedSubview(adviceBody)
        adviceBox.isHidden = true

        // Every row of a wrapping label must be driven from the TOP: an
        // NSTextField that grows inside a stack whose alignment is not
        // top/leading gets centred on its old height and the second line
        // lands ON the first one (the "文字上下行重叠" report).
        for wrapper in [hintLabel, adviceBody] {
            wrapper.cell?.wraps = true
            wrapper.cell?.isScrollable = false
        }

        let stack = NSStackView(views: [header, hintLabel, pathRow, adviceBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setCustomSpacing(10, after: header)
        addSubview(stack)

        let inset: CGFloat = 12
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
        let inner = width - inset * 2
        for view in [hintLabel, pathRow, adviceBody] {
            view.widthAnchor.constraint(equalToConstant: inner).isActive = true
        }
    }

    // MARK: Show

    /// Renders `item` and kicks off the AI advice when allowed.
    func show(item: CleanItem, allowAI: Bool) {
        self.item = item
        adviceTask?.cancel()
        adviceTask = nil

        iconView.image = CleanerIcons.image(for: item.url, kind: item.kind, side: 30)
        titleLabel.stringValue = item.displayName

        var meta: [String] = [CleanerFormat.size(item.byteSize)]
        if item.isDirectory { meta.append("文件夹") }
        meta.append(item.policy == .direct ? "直接删除，不可恢复" : "移到废纸篓，可还原")
        if let access = item.lastAccess { meta.append("最近访问 " + CleanerFormat.relative(access)) }
        metaLabel.stringValue = meta.joined(separator: " · ")

        hintLabel.stringValue = item.hint ?? item.detail ?? ""
        hintLabel.isHidden = hintLabel.stringValue.isEmpty
        pathField.stringValue = CleanerFormat.path(item.url)
        openButton.isHidden = !item.isDirectory && item.kind != .app && item.kind != .diskImage

        adviceBox.isHidden = true
        hasAttemptedAdvice = false
        guard allowAI else { return }
        if let cached = Self.cachedAdvice(for: item.url) {
            showAdvice(cached)
            onAdviceChange?(item.id, cached)
            return
        }
        showAdvice(nil, loading: true)
        hasAttemptedAdvice = true
        adviceTask = Task { [weak self] in
            let advice = await CleanerAIService.shared.advice(for: item)
            guard !Task.isCancelled, let self, self.item?.id == item.id else { return }
            self.showAdvice(advice)
            if let advice {
                Self.storeAdvice(advice, for: item.url)
                self.onAdviceChange?(item.id, advice)
            }
        }
    }

    private func showAdvice(_ advice: CleanerAdviceInfo?, loading: Bool = false) {
        defer { onLayoutChanged?() }
        adviceBox.isHidden = false
        adviceBody.isHidden = loading || advice == nil
        adviceBox.alphaValue = 1
        if loading {
            adviceTitle.stringValue = "AI 正在分析这个文件…"
            adviceTitle.textColor = .secondaryLabelColor
            adviceIcon.image = nil
            adviceSpinner.startAnimation(nil)
            return
        }
        adviceSpinner.stopAnimation(nil)
        guard let advice else {
            // Distinguish "no provider" from "the call failed": a missing
            // provider is a setup hint, a failure is a retry hint, and hiding
            // the row entirely made the feature look broken.
            let configured = CleanerAIService.shared.isConfigured
            adviceBox.isHidden = !configured && !hasAttemptedAdvice
            adviceTitle.stringValue = configured ? "AI 建议获取失败" : "AI 建议未启用"
            adviceTitle.textColor = .tertiaryLabelColor
            adviceIcon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            adviceIcon.contentTintColor = .tertiaryLabelColor
            adviceBody.stringValue = configured
                ? "网络或服务不可用，稍后重新点开该文件即可重试。"
                : "在设置中配置可用的 AI 服务后，这里会解释该文件的用途并给出清理建议。"
            adviceBody.isHidden = false
            return
        }
        adviceTitle.stringValue = "AI 建议 · " + advice.level.title
        adviceTitle.textColor = advice.level == .safe ? .systemGreen
            : (advice.level == .caution ? .systemOrange : .systemRed)
        adviceIcon.image = NSImage(systemSymbolName: advice.level.symbol, accessibilityDescription: nil)
        adviceIcon.contentTintColor = adviceTitle.textColor
        let impact = advice.impact.isEmpty ? "" : "\n" + advice.impact
        adviceBody.stringValue = advice.summary + impact
        adviceBody.isHidden = false
    }

    // MARK: Advice cache

    private static func cachedAdvice(for url: URL) -> CleanerAdviceInfo? {
        adviceCache[url.path]
    }

    private static func storeAdvice(_ advice: CleanerAdviceInfo, for url: URL) {
        adviceCache[url.path] = advice
    }

    // MARK: Actions

    @objc private func reveal() {
        guard let item else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    @objc private func openItem() {
        guard let item else { return }
        NSWorkspace.shared.open(item.url)
    }
}

// MARK: - Selectable group card

/// One scan group rendered as a Theme card: header (icon + name + size badge +
/// tri-state checkbox), a subtitle and an expandable item list. Clicking an
/// item asks the page for its detail panel.
final class CleanerGroupCard: NSView {

    /// Reports the new selection for the group.
    var onSelectionChanged: ((Bool) -> Void)?
    /// Header checkbox tapped: select or clear EVERY item (the card does the
    /// work; the page only refreshes its totals).
    var onGroupToggle: ((Bool) -> Void)?
    /// Fired when the user clicks a row (not its checkbox) — show details.
    var onInspect: ((CleanItem) -> Void)?

    private let tileHost = NSView()
    private let countLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let expandButton = Theme.iconButton(symbol: "chevron.right")
    private let itemsStack = NSStackView()
    private let itemsContainer = NSView()
    private var isExpanded = false
    private var isUpdating = false

    private var group: CleanGroup
    /// Authoritative selection read back by the page after a click.
    private(set) var currentGroup: CleanGroup
    var groupID: UUID { currentGroup.id }
    private let content = NSStackView()

    init(group: CleanGroup, width: CGFloat) {
        self.group = group
        self.currentGroup = group
        super.init(frame: .zero)
        build(width: width)
        apply(group: group)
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

        countLabel.font = Theme.caption()
        countLabel.textColor = .tertiaryLabelColor

        sizeLabel.font = .systemFont(ofSize: 13, weight: .bold)
        sizeLabel.textColor = .labelColor
        sizeLabel.alignment = .right

        checkbox.target = self
        checkbox.action = #selector(toggleGroup)
        checkbox.allowsMixedState = true
        checkbox.setAccessibilityLabel("选择 \(group.title)")

        expandButton.target = self
        expandButton.action = #selector(toggleExpanded)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // `width` is the CARD width; the stack inside is inset by `pad` on
        // both sides, so every inner row must use `inner` or the card's own
        // width constraint fights them.
        let inner = width - pad * 2

        let headerRow = NSStackView(views: [checkbox, tileHost, titleLabel, countLabel, spacer,
                                            sizeLabel, expandButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: inner).isActive = true

        subtitleLabel.font = Theme.caption()
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.widthAnchor.constraint(equalToConstant: inner - 26).isActive = true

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
        content.addArrangedSubview(subtitleLabel)
        content.addArrangedSubview(itemsContainer)
        // Small groups start OPEN: the file names and their hints are the
        // whole point of the page ("let me see what this actually is").
        // Large groups stay collapsed so the list stays scannable.
        isExpanded = group.items.count <= 10
        updateExpansionAppearance()
    }

    // MARK: Apply

    func apply(group: CleanGroup) {
        self.group = group
        self.currentGroup = group
        isUpdating = true
        titleLabel.stringValue = group.title
        countLabel.stringValue = "\(group.items.count) 项"
        selectAllCountLabel.stringValue = "全选本组 \(group.items.count) 项"
        subtitleLabel.stringValue = group.subtitle
        sizeLabel.stringValue = CleanerFormat.size(group.totalSize)
        isUpdating = false
        updateGroupCheckbox()
        applyTile(for: group)
        rebuildItems()
    }

    /// Gradient tile matching the group's content type — the colour block is
    /// what makes the card list scannable at a glance.
    private func applyTile(for group: CleanGroup) {
        for view in tileHost.subviews { view.removeFromSuperview() }
        let kind = group.items.first?.kind ?? .folder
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

    private func rebuildItems() {
        for view in itemsStack.arrangedSubviews {
            itemsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        // A select-all row at the TOP of the open list: the header tri-state
        // box is tiny and easy to miss once the card is expanded.
        itemsStack.addArrangedSubview(selectAllRow)
        selectAllRow.widthAnchor.constraint(equalTo: itemsStack.widthAnchor).isActive = true

        for item in group.items.prefix(60) {
            let row = CleanerItemRow(item: item, width: 0)
            row.onToggle = { [weak self] selected in
                self?.itemSelectionChanged(id: item.id, selected: selected)
            }
            row.onInspect = { [weak self] in self?.onInspect?(item) }
            itemsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: itemsStack.widthAnchor).isActive = true
        }

        if group.items.count > 60 {
            let more = NSTextField(labelWithString: "其余 \(group.items.count - 60) 项未在此展开，清理时仍会一并处理。")
            more.font = Theme.caption()
            more.textColor = .tertiaryLabelColor
            itemsStack.addArrangedSubview(more)
        }
    }

    // MARK: Selection

    /// Toggling ONE row only updates that row and the header tri-state. The
    /// item list used to be rebuilt on every click, which re-created dozens
    /// of views mid-interaction — while scrolling, the row rebuilt under the
    /// cursor could swallow the next click and appear to "select itself".
    private func itemSelectionChanged(id: UUID, selected: Bool) {
        guard let index = group.items.firstIndex(where: { $0.id == id }) else { return }
        group.items[index].isSelected = selected
        currentGroup = group
        updateGroupCheckbox()
        onSelectionChanged?(selected)
    }

    /// Programmatic per-item update (AI "建议保留" unchecks a row).
    func setItemSelected(id: UUID, selected: Bool) {
        guard let index = group.items.firstIndex(where: { $0.id == id }) else { return }
        group.items[index].isSelected = selected
        currentGroup = group
        for view in itemsStack.arrangedSubviews {
            guard let row = view as? CleanerItemRow, row.itemID == id else { continue }
            row.setChecked(selected)
        }
        updateGroupCheckbox()
    }

    /// Select-all / clear-all without rebuilding the rows.
    func setAllSelected(_ selected: Bool) {
        group.setAllSelected(selected)
        currentGroup = group
        for view in itemsStack.arrangedSubviews {
            (view as? CleanerItemRow)?.setChecked(selected)
        }
        updateGroupCheckbox()
    }

    private func updateGroupCheckbox() {
        isUpdating = true
        checkbox.state = group.isAllSelected ? .on : (group.isPartiallySelected ? .mixed : .off)
        selectAllCheckbox.state = group.isAllSelected ? .on : .off
        selectAllCheckbox.title = group.isAllSelected ? "取消全选" : "全选"
        isUpdating = false
    }

    private let selectAllCountLabel = NSTextField(labelWithString: "")

    /// "全选 / 取消全选" row shown as the first line of the expanded list.
    private lazy var selectAllRow: NSView = {
        selectAllCheckbox.target = self
        selectAllCheckbox.action = #selector(toggleAllFromList)
        selectAllCheckbox.font = Theme.caption()
        selectAllCheckbox.translatesAutoresizingMaskIntoConstraints = false

        let count = selectAllCountLabel
        count.font = Theme.caption()
        count.textColor = .tertiaryLabelColor

        let row = NSStackView(views: [selectAllCheckbox, count])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 1, left: 0, bottom: 3, right: 0)
        return row
    }()

    private lazy var selectAllCheckbox: NSButton = {
        let box = NSButton(checkboxWithTitle: "全选", target: nil, action: nil)
        box.font = Theme.caption()
        box.setAccessibilityLabel("全选本组项目")
        return box
    }()

    @objc private func toggleAllFromList() {
        guard !isUpdating else { return }
        let select = selectAllCheckbox.state == .on
        setAllSelected(select)
        onSelectionChanged?(select)
    }

    @objc private func toggleGroup() {
        guard !isUpdating else { return }
        // A mixed/off group becomes fully selected; a fully selected one clears.
        onGroupToggle?(checkbox.state != .off)
    }

    @objc private func toggleExpanded() {
        isExpanded.toggle()
        updateExpansionAppearance()
    }

    private func updateExpansionAppearance() {
        itemsContainer.isHidden = !isExpanded
        Theme.setSymbol(isExpanded ? "chevron.down" : "chevron.right", on: expandButton)
    }
}

// MARK: - Item row

/// One scannable item: checkbox + Finder icon + name/path + size. Clicking the
/// text area (not the checkbox) inspects it, which is how the user learns what
/// the file is and where it lives.
final class CleanerItemRow: NSView {

    var onToggle: ((Bool) -> Void)?
    var onInspect: (() -> Void)?

    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    /// Identity of the item this row renders — lets the card update ONE row
    /// instead of rebuilding the whole list.
    private(set) var itemID: UUID

    init(item: CleanItem, width: CGFloat) {
        itemID = item.id
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        build(width: width)
        apply(item)
    }

    /// Updates only the checkbox (programmatic selection change).
    func setChecked(_ selected: Bool) {
        checkbox.state = selected ? .on : .off
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = 6
        // NO hover fill: two-finger scrolling slides rows under a stationary
        // cursor, so the hover tint lit up whatever row happened to pass
        // beneath it — read as "scrolling selects items". The chevron is
        // always visible instead, which already advertises "click me".
        layer?.backgroundColor = nil
    }

    private func build(width: CGFloat) {
        checkbox.target = self
        checkbox.action = #selector(toggle)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
        ])

        nameLabel.font = Theme.body()
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        detailLabel.font = Theme.caption()
        detailLabel.textColor = .tertiaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sizeLabel.font = Theme.caption()
        sizeLabel.textColor = .secondaryLabelColor
        sizeLabel.alignment = .right
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)

        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            chevron.widthAnchor.constraint(equalToConstant: 8),
            chevron.heightAnchor.constraint(equalToConstant: 10),
        ])

        let row = NSStackView(views: [checkbox, iconView, nameLabel, detailLabel,
                                      sizeLabel, chevron])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])

        // Inline hint (why the file exists) replaces the secondary line; the
        // path moves to the detail panel and the tooltip.
        detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
    }

    func apply(_ item: CleanItem) {
        checkbox.state = item.isSelected ? .on : .off
        checkbox.setAccessibilityLabel(item.displayName)
        iconView.image = CleanerIcons.image(for: item.url, kind: item.kind, side: 18)
        nameLabel.stringValue = item.displayName
        // A hint explains WHY the file exists (large files); otherwise show
        // where it lives — repeating one group-level sentence on every row
        // told the user nothing.
        detailLabel.stringValue = item.hint ?? CleanerFormat.path(item.url)
        detailLabel.isHidden = detailLabel.stringValue.isEmpty
        sizeLabel.stringValue = CleanerFormat.size(item.byteSize)
        toolTip = CleanerFormat.path(item.url)
    }

    // MARK: Interaction

    @objc private func toggle() {
        onToggle?(checkbox.state == .on)
    }

    override func mouseDown(with event: NSEvent) {
        // The checkbox keeps its own click; anything else inspects the item.
        // A tap that merely STOPS an inertial scroll must not open the panel.
        guard event.momentumPhase.isEmpty else { return }
        onInspect?()
    }

    /// Labels and the icon would otherwise swallow the click, so the whole
    /// row (minus the checkbox) forwards to `mouseDown`.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit === checkbox || hit.isDescendant(of: checkbox) { return hit }
        return self
    }

    /// Keep two-finger scrolling working even though the row swallows clicks.
    override func scrollWheel(with event: NSEvent) {
        if let next = nextResponder { next.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
    }

    // No hover state at all: scrolling must never paint a row.
}

// MARK: - Confirmation sheet

/// Modal confirmation before any destructive batch. The message spells out
/// the count, the size, the deletion method and whether it is reversible.
enum CleanerConfirm {

    static func ask(window: NSWindow?,
                    title: String,
                    count: Int,
                    bytes: Int64,
                    hasDirect: Bool,
                    hasTrash: Bool,
                    irreversibleNote: String? = nil) -> Bool {
        let alert = makeAlert(title: title, count: count, bytes: bytes,
                              hasDirect: hasDirect, hasTrash: hasTrash,
                              irreversibleNote: irreversibleNote)
        if let window, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func makeAlert(title: String,
                                  count: Int,
                                  bytes: Int64,
                                  hasDirect: Bool,
                                  hasTrash: Bool,
                                  irreversibleNote: String?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title

        var lines: [String] = []
        lines.append("共 \(CleanerFormat.count(count))，合计 \(CleanerFormat.size(bytes))。")
        if hasDirect {
            lines.append("• 缓存与日志将直接删除，无法恢复。")
        }
        if hasTrash {
            lines.append("• 用户文件与应用将移到废纸篓，可从废纸篓还原。")
        }
        if let irreversibleNote {
            lines.append("• \(irreversibleNote)")
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "确认清理")
        alert.addButton(withTitle: "取消")

        // Destructive default: 取消 is the default button so a stray Return
        // never deletes anything.
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\r"
        return alert
    }
}

// MARK: - Result banner

/// Inline summary after a batch: freed space, counts and any failures.
func makeCleanerResultBanner(result: CleanResult) -> NSView {
    let icon = NSImageView()
    icon.image = NSImage(systemSymbolName: result.failures.isEmpty
                         ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                         accessibilityDescription: nil)
    icon.contentTintColor = result.failures.isEmpty ? .systemGreen : .systemOrange
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 16).isActive = true

    var text = "已释放 \(CleanerFormat.size(result.freedBytes))"
    if result.trashedCount > 0 {
        text += "，\(result.trashedCount) 项已移到废纸篓（\(CleanerFormat.size(result.trashedBytes))）"
    }
    if !result.failures.isEmpty {
        text += "；\(result.failures.count) 项失败"
    }

    let label = NSTextField(wrappingLabelWithString: text)
    label.font = Theme.body()
    label.textColor = result.failures.isEmpty ? .labelColor : .systemOrange
    label.maximumNumberOfLines = 3

    let row = NSStackView(views: [icon, label])
    row.orientation = .horizontal
    row.alignment = .top
    row.spacing = 6
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}

// MARK: - Warning card

func makeCleanerWarningCard(_ warning: CleanWarning,
                            onOpenSettings: @escaping () -> Void) -> CardView {
    let card = Theme.card()
    let title = NSTextField(labelWithString: "⚠︎ " + warning.title)
    title.font = Theme.sectionTitle()
    title.textColor = .systemOrange
    card.content.addArrangedSubview(title)
    card.content.addArrangedSubview(Theme.hint(warning.message))
    if warning.needsFullDiskAccess {
        let button = Theme.button("打开「完全磁盘访问权限」设置", symbol: "gearshape")
        button.target = CleanerActionProxy.shared
        CleanerActionProxy.shared.action = onOpenSettings
        button.action = #selector(CleanerActionProxy.fire)
        card.content.addArrangedSubview(button)
    }
    return card
}

/// Small closure trampoline for NSButton targets (AppKit targets are
/// selector-based, closures are not).
final class CleanerActionProxy: NSObject {
    static let shared = CleanerActionProxy()
    var action: (() -> Void)?

    @objc func fire() {
        action?()
    }
}

// MARK: - Permissions

enum CleanerPermissions {
    static func openFullDiskAccessSettings() {
        let modern = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
        let legacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        if let url = URL(string: modern), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: legacy) {
            NSWorkspace.shared.open(url)
        }
    }
}
