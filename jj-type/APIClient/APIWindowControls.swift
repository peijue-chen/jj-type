//
//  APIWindowControls.swift
//  jj-type
//
//  Apifox-shaped building blocks for the API client window: the open-request
//  tab strip, the underline section tabs (Params / Body / Headers with live
//  counts), the body-type pill row, the filled HTTP-method badge, the sidebar
//  tree model + row view and the key-value editor row.
//
//  Fills and strokes are hand-drawn (the DownloadTabPill precedent): macOS 26
//  ignores `bezelColor` on stock rounded controls, so a themed selection state
//  is only reproducible by drawing it.
//

import AppKit

// MARK: - HTTP method badge

enum APIMethodStyle {
    static func color(_ method: HTTPMethod) -> NSColor {
        switch method {
        case .get: return .systemGreen
        case .post: return .systemOrange
        case .put: return .systemBlue
        case .patch: return .systemPurple
        case .delete: return .systemRed
        case .head: return .systemTeal
        case .options: return .secondaryLabelColor
        }
    }
}

/// Filled method badge (white monosp glyphs on the method colour) — the most
/// recognisable signal in an Apifox / Postman tree.
final class APIMethodBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")
    private let fontSize: CGFloat
    private var fill: NSColor = .systemGreen

    init(method: HTTPMethod, fontSize: CGFloat = 9) {
        self.fontSize = fontSize
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedSystemFont(ofSize: fontSize, weight: .bold)
        label.alignment = .center
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        update(method: method)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(method: HTTPMethod) {
        label.stringValue = method.rawValue
        fill = APIMethodStyle.color(method)
        layer?.backgroundColor = fill.cgColor
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let font = label.font ?? NSFont.systemFont(ofSize: fontSize)
        let width = (label.stringValue as NSString).size(withAttributes: [.font: font]).width
        return NSSize(width: ceil(width) + 8, height: ceil(fontSize) + 7)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = 3
        // Re-resolve the dynamic colour on appearance changes.
        layer?.backgroundColor = fill.cgColor
    }
}

// MARK: - Underline section tabs

/// Underlined tab row (Params | Body | Headers): the selected title turns bold
/// and a 2 pt accent rule slides under it, over a full-width hairline.
final class APISectionTabStrip: NSView {
    var onSelect: ((Int) -> Void)?
    private(set) var selectedIndex = 0

    private let stack = NSStackView()
    private let rule = NSView()
    private var buttons: [NSButton] = []
    private var titles: [String] = []

    init(titles: [String], showsHairline: Bool = true) {
        self.titles = titles
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 34).isActive = true

        if showsHairline {
            let hairline = NSBox()
            hairline.boxType = .separator
            hairline.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hairline)
            NSLayoutConstraint.activate([
                hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
                hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
                hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        rule.wantsLayer = true
        rule.layer?.backgroundColor = Theme.accent.cgColor
        rule.layer?.cornerRadius = 1
        rule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rule)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 22
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 4, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for (index, title) in titles.enumerated() {
            let button = NSButton(title: title, target: self, action: #selector(tabTapped(_:)))
            button.isBordered = false
            button.bezelStyle = .inline
            button.focusRingType = .none
            button.tag = index
            button.font = .systemFont(ofSize: 13)
            stack.addArrangedSubview(button)
            buttons.append(button)
        }
        applyTitles()
        select(index: 0, notify: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Re-renders the titles with live counters (`Body 3`), the count tinted.
    func update(counts: [Int]) {
        guard counts.count == buttons.count else { return }
        countsByIndex = counts
        applyTitles()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private var countsByIndex: [Int] = []

    func select(index: Int, notify: Bool = true) {
        guard index >= 0, index < buttons.count else { return }
        selectedIndex = index
        applyTitles()
        needsLayout = true
        if notify { onSelect?(index) }
    }

    override func layout() {
        super.layout()
        rule.isHidden = !buttons.indices.contains(selectedIndex)
        guard rule.isHidden == false else { return }
        let button = buttons[selectedIndex]
        let frame = button.convert(button.bounds, to: self)
        rule.frame = NSRect(x: frame.minX + 1,
                            y: 2,
                            width: max(frame.width - 2, 14),
                            height: 2)
    }

    @objc private func tabTapped(_ sender: NSButton) {
        select(index: sender.tag)
    }

    private func applyTitles() {
        for (index, button) in buttons.enumerated() {
            let base = titles[index]
            let count = index < countsByIndex.count ? countsByIndex[index] : 0
            let text = NSMutableAttributedString(
                string: base,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13,
                                             weight: index == selectedIndex ? .semibold : .regular),
                    .foregroundColor: index == selectedIndex ? NSColor.labelColor : NSColor.secondaryLabelColor,
                ])
            if count > 0 {
                text.append(NSAttributedString(
                    string: " \(count)",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                        .foregroundColor: Theme.accent,
                    ]))
            }
            button.attributedTitle = text
        }
    }
}

// MARK: - Body-type pills

/// Horizontally arranged pills for the request-body type.
final class APIBodyPillRow: NSView {
    var onSelect: ((APIBodyPill) -> Void)?

    private let stack = NSStackView()
    private var pills: [APIBodyPill] = []
    private var buttons: [APIPillButton] = []

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setPills(_ pills: [APIBodyPill]) {
        guard pills != self.pills else { return }
        for button in buttons {
            stack.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        buttons = []
        self.pills = pills
        for (index, pill) in pills.enumerated() {
            let button = APIPillButton(index: index, pill: pill)
            button.onTap = { [weak self] tapped in
                guard let self, pills.indices.contains(tapped) else { return }
                self.choose(pills[tapped], fromUser: true)
            }
            stack.addArrangedSubview(button)
            buttons.append(button)
        }
    }

    /// Syncs the highlighted pill without firing `onSelect` (apply a spec).
    func select(_ pill: APIBodyPill) {
        choose(pill, fromUser: false)
    }

    private func choose(_ pill: APIBodyPill, fromUser: Bool) {
        for button in buttons {
            button.isActive = button.pill == pill
        }
        if fromUser { onSelect?(pill) }
    }
}

/// One body-type pill.
final class APIPillButton: NSButton {
    let index: Int
    let pill: APIBodyPill
    var onTap: ((Int) -> Void)?
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            restyle()
            needsDisplay = true
        }
    }

    private var hovered = false {
        didSet { needsDisplay = true }
    }
    private var hoverTracking: NSTrackingArea?

    init(index: Int, pill: APIBodyPill) {
        self.index = index
        self.pill = pill
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        target = self
        action = #selector(tapped)
        toolTip = pill.contentTypeHint
        translatesAutoresizingMaskIntoConstraints = false
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let textWidth = ceil(attributedTitle.size().width)
        return NSSize(width: max(textWidth + 20, 34), height: 24)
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
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: 6, yRadius: 6)
        if isActive {
            Theme.accent.withAlphaComponent(0.14).setFill()
            path.fill()
            Theme.accent.withAlphaComponent(0.5).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else if hovered {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            path.fill()
        }
        super.draw(dirtyRect)
    }

    @objc private func tapped() {
        onTap?(index)
    }

    private func restyle() {
        let font = NSFont.systemFont(ofSize: 12, weight: isActive ? .semibold : .regular)
        let color: NSColor = isActive ? Theme.accent : .secondaryLabelColor
        attributedTitle = NSAttributedString(string: pill.displayName, attributes: [
            .font: font,
            .foregroundColor: color,
        ])
        invalidateIntrinsicContentSize()
    }
}

// MARK: - Open-request tab strip

struct APIRequestTabInfo {
    let id: UUID
    let method: HTTPMethod
    let title: String
    let isDirty: Bool
}

/// Top strip holding one tab per open request plus a trailing 「新建」 button.
final class APIRequestTabBar: NSView {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onTabMenu: ((UUID) -> Void)?
    var onNewTab: (() -> Void)?
    var onNewTabMenu: (() -> Void)?

    private let stack = NSStackView()
    private let scroll = NSScrollView()
    private let newButton = NSButton()
    private var tabViews: [APITabItemView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 40).isActive = true

        let hairline = NSBox()
        hairline.boxType = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hairline)

        newButton.isBordered = false
        newButton.bezelStyle = .inline
        newButton.focusRingType = .none
        newButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新建请求")
        newButton.imagePosition = .imageOnly
        newButton.contentTintColor = .secondaryLabelColor
        newButton.target = self
        newButton.action = #selector(newTabClicked)
        newButton.toolTip = "新建请求（右键更多）"
        newButton.translatesAutoresizingMaskIntoConstraints = false
        newButton.sendAction(on: [.leftMouseUp, .rightMouseUp])
        newButton.widthAnchor.constraint(equalToConstant: 26).isActive = true
        newButton.heightAnchor.constraint(equalToConstant: 24).isActive = true

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.distribution = .fill
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        stack.addArrangedSubview(newButton)

        scroll.documentView = stack
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: hairline.topAnchor),
            // NO width pin to the clip view: with `.fill` distribution the slack
            // would land on the first tab (its badge stretched across the bar).
            // The stack sizes to its tabs and the scroller takes over on overflow.
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    func reload(tabs: [APIRequestTabInfo], selectedID: UUID?) {
        for view in tabViews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        tabViews = []
        for info in tabs {
            let item = APITabItemView(info: info, selected: info.id == selectedID)
            item.onSelect = { [weak self] id in self?.onSelect?(id) }
            item.onClose = { [weak self] id in self?.onClose?(id) }
            item.onMenu = { [weak self] id in self?.onTabMenu?(id) }
            stack.insertArrangedSubview(item, at: tabViews.count)
            tabViews.append(item)
        }
        stack.removeArrangedSubview(newButton)
        stack.addArrangedSubview(newButton)
    }

    @objc private func newTabClicked(_ sender: NSButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            onNewTabMenu?()
        } else {
            onNewTab?()
        }
    }
}

/// One tab in APIRequestTabBar.
final class APITabItemView: NSView {
    let tabID: UUID
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onMenu: ((UUID) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var hovered = false {
        didSet { updateAppearance() }
    }
    private var hoverTracking: NSTrackingArea?
    private let selected: Bool

    init(info: APIRequestTabInfo, selected: Bool) {
        self.tabID = info.id
        self.selected = selected
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        // A dirty tab needs a VISIBLE marker: the earlier trailing space reserved
        // room for a dot that was never drawn, so unsaved edits looked saved. The
        // dot goes in FRONT because a long title truncates at the tail, which would
        // drop a trailing marker exactly when the tab is widest.
        titleLabel.stringValue = info.isDirty ? "● \(info.title)" : info.title
        titleLabel.font = .systemFont(ofSize: 12, weight: selected ? .semibold : .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        let badge = APIMethodBadgeView(method: info.method, fontSize: 8)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)

        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.focusRingType = .none
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.toolTip = "关闭标签"
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 2),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 170),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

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

    override func mouseDown(with event: NSEvent) {
        onSelect?(tabID)
    }

    override func rightMouseDown(with event: NSEvent) {
        onMenu?(tabID)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = 6
    }

    @objc private func closeClicked() {
        onClose?(tabID)
    }

    private func updateAppearance() {
        titleLabel.textColor = selected ? .labelColor : .secondaryLabelColor
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isHidden = !(selected || hovered)
        if selected {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        } else if hovered {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

// MARK: - Sidebar tree

enum APITreeNodeKind {
    case collection(id: UUID, name: String, requestCount: Int)
    case folder(id: UUID, name: String, requestCount: Int)
    case request(APISavedRequest)
}

final class APITreeNode {
    let kind: APITreeNodeKind
    let children: [APITreeNode]
    let searchText: String
    /// Owning collection, and the owning folder when the node lives inside one —
    /// context menus need both without walking the outline.
    let collectionID: UUID
    let folderID: UUID?

    init(kind: APITreeNodeKind, children: [APITreeNode], searchText: String,
         collectionID: UUID, folderID: UUID?) {
        self.kind = kind
        self.children = children
        self.searchText = searchText
        self.collectionID = collectionID
        self.folderID = folderID
    }
}

enum APISidebarTree {
    /// Builds collection → folder → request rows. A non-empty query keeps only
    /// branches that contain a matching request, so the tree never shows an
    /// empty container while filtering.
    static func build(collections: [APICollection], query: String) -> [APITreeNode] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return collections.compactMap { collection in
            let children = folderNodes(collection.folders, needle: needle,
                                       collectionID: collection.id)
                + requestNodes(collection.requests, needle: needle,
                               collectionID: collection.id, folderID: nil)
            guard needle.isEmpty || !children.isEmpty else { return nil }
            return APITreeNode(kind: .collection(id: collection.id,
                                                 name: collection.name,
                                                 requestCount: collection.requestCount),
                               children: children,
                               searchText: collection.name.lowercased(),
                               collectionID: collection.id,
                               folderID: nil)
        }
    }

    private static func folderNodes(_ folders: [APIFolder], needle: String,
                                    collectionID: UUID) -> [APITreeNode] {
        folders.compactMap { folder in
            let children = folderNodes(folder.folders, needle: needle, collectionID: collectionID)
                + requestNodes(folder.requests, needle: needle,
                               collectionID: collectionID, folderID: folder.id)
            guard needle.isEmpty || !children.isEmpty else { return nil }
            return APITreeNode(kind: .folder(id: folder.id,
                                             name: folder.name,
                                             requestCount: folder.requestCount),
                               children: children,
                               searchText: folder.name.lowercased(),
                               collectionID: collectionID,
                               folderID: folder.id)
        }
    }

    private static func requestNodes(_ requests: [APISavedRequest], needle: String,
                                     collectionID: UUID, folderID: UUID?) -> [APITreeNode] {
        requests.filter { request in
            needle.isEmpty
                || request.name.lowercased().contains(needle)
                || request.spec.method.rawValue.lowercased().contains(needle)
                || request.spec.url.lowercased().contains(needle)
        }.map { request in
            // `searchText` feeds NSOutlineView's type-ahead, which the sidebar search
            // field does NOT go through — and a title no longer carries the method, so
            // typing "post" would have found nothing here.
            let haystack = "\(request.name) \(request.spec.method.rawValue) \(request.spec.url)"
            return APITreeNode(kind: .request(request), children: [],
                               searchText: haystack.lowercased(),
                               collectionID: collectionID, folderID: folderID)
        }
    }
}

/// Sidebar row: method badge for requests, tinted symbol for containers,
/// trailing request counter, and a subtle fill when selected.
final class APISidebarRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("apiSidebarRow")

    private let badge = APIMethodBadgeView(method: .get, fontSize: 8)
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let spacer = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        wantsLayer = true

        symbolView.translatesAutoresizingMaskIntoConstraints = false
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            symbolView.widthAnchor.constraint(equalToConstant: 14),
            symbolView.heightAnchor.constraint(equalToConstant: 14),
        ])

        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.font = Theme.caption()
        countLabel.textColor = .tertiaryLabelColor
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [badge, symbolView, titleLabel, spacer, countLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(node: APITreeNode, selected: Bool) {
        switch node.kind {
        case .collection(_, let name, let count):
            badge.isHidden = true
            symbolView.isHidden = false
            symbolView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
            symbolView.contentTintColor = Theme.accent
            titleLabel.stringValue = name
            titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
            countLabel.stringValue = count > 0 ? "\(count)" : ""
        case .folder(_, let name, let count):
            badge.isHidden = true
            symbolView.isHidden = false
            symbolView.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            symbolView.contentTintColor = .secondaryLabelColor
            titleLabel.stringValue = name
            titleLabel.font = .systemFont(ofSize: 12)
            countLabel.stringValue = count > 0 ? "\(count)" : ""
        case .request(let request):
            badge.isHidden = false
            symbolView.isHidden = true
            badge.update(method: request.spec.method)
            titleLabel.stringValue = request.name
            titleLabel.font = .systemFont(ofSize: 12)
            countLabel.stringValue = ""
        }
        titleLabel.textColor = selected ? .labelColor : .secondaryLabelColor
        layer?.backgroundColor = selected
            ? Theme.accent.withAlphaComponent(0.14).cgColor
            : NSColor.clear.cgColor
        layer?.cornerRadius = 5
    }
}

// MARK: - Key-value editor row

/// One editable 启用 / 键 / 值 / 删除 row, shared by Params, Headers and the
/// form-data / x-www-form-urlencoded body editors.
final class APIKeyValueRowView: NSView, NSTextFieldDelegate {
    var onToggle: ((Bool) -> Void)?
    var onKeyChange: ((String) -> Void)?
    var onValueChange: ((String) -> Void)?
    var onRemove: (() -> Void)?

    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let keyField = NSTextField()
    private let valueField = NSTextField()
    private let removeButton = NSButton(title: "", target: nil, action: nil)

    init(enabled: Bool, key: String, value: String,
         keyPlaceholder: String, valuePlaceholder: String,
         toggleToolTip: String, removeToolTip: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        checkbox.state = enabled ? .on : .off
        checkbox.target = self
        checkbox.action = #selector(toggled)
        checkbox.toolTip = toggleToolTip

        keyField.stringValue = key
        keyField.placeholderString = keyPlaceholder
        valueField.stringValue = value
        valueField.placeholderString = valuePlaceholder
        for field in [keyField, valueField] {
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.controlSize = .small
            field.bezelStyle = .roundedBezel
            field.delegate = self
        }
        keyField.translatesAutoresizingMaskIntoConstraints = false
        // FIXED key column: hugging priorities alone do not shrink the
        // macOS 26 hosting-backed text field, so the key field used to swallow
        // the row and leave the value field 0 pt wide.
        keyField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        keyField.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        valueField.translatesAutoresizingMaskIntoConstraints = false
        valueField.setContentHuggingPriority(.init(1), for: .horizontal)
        valueField.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                     accessibilityDescription: "删除")
        removeButton.isBordered = false
        removeButton.imagePosition = .imageOnly
        removeButton.contentTintColor = .tertiaryLabelColor
        removeButton.target = self
        removeButton.action = #selector(removed)
        removeButton.toolTip = removeToolTip
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            removeButton.widthAnchor.constraint(equalToConstant: 18),
            removeButton.heightAnchor.constraint(equalToConstant: 18),
        ])

        let stack = NSStackView(views: [checkbox, keyField, valueField, removeButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === keyField {
            onKeyChange?(field.stringValue)
        } else if field === valueField {
            onValueChange?(field.stringValue)
        }
    }

    @objc private func toggled() {
        onToggle?(checkbox.state == .on)
    }

    @objc private func removed() {
        onRemove?()
    }
}

/// Column captions above a key-value stack; mirrors APIKeyValueRowView's
/// leading checkbox / trailing delete gutters so the captions line up.
final class APIKeyValueHeaderRow: NSView {
    init(keyTitle: String, valueTitle: String) {
        super.init(frame: .zero)
        // Two DISTINCT spacer views: reusing one instance in an NSStackView
        // re-parents it to the last slot, which leaves the leading slot
        // unsized and pushes the captions outside the clip view (they render
        // as a missing header row).
        let leadingGutter = NSView()
        leadingGutter.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let trailingGutter = NSView()
        trailingGutter.widthAnchor.constraint(equalToConstant: 18).isActive = true

        let key = NSTextField(labelWithString: keyTitle)
        key.font = Theme.caption()
        key.textColor = .secondaryLabelColor
        // Matches APIKeyValueRowView's fixed 200 pt key column so the captions
        // sit over the fields they describe.
        key.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let value = NSTextField(labelWithString: valueTitle)
        value.font = Theme.caption()
        value.textColor = .secondaryLabelColor
        value.setContentHuggingPriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [leadingGutter, key, value, trailingGutter])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
