//
//  DevToolWindowController.swift
//  jj-type
//
//  Developer tool window (⌥J, utils-8): JSON format/minify, JSON↔string
//  (escape/unescape a JSON string literal), Base64 and URI
//  (encodeURIComponent semantics) encode/decode. JSON formatting renders an
//  expandable/collapsible NSOutlineView tree (nodes built LAZILY per branch —
//  a 10 MB JSON never materializes its wrapper nodes until unfolded), with a
//  tree/text segmented switch.
//
//  Large-document policy: both text views are TextKit 2
//  (`NSTextView(usingTextLayoutManager:)`). TextKit 1 lays the WHOLE document
//  out on assignment — a 6 MB / 116k-line JSON costs ~2 s per layout and
//  re-lays out on every edit, which is what made ⌥J feel frozen. TextKit 2
//  lays out only what is on screen, so assigning a multi-MB string stays in
//  the millisecond range and typing/scrolling never re-lays out the document.
//  On top of that, a tree-mode result skips the text render entirely: the
//  document is only handed to the text view when 文本 is opened, while
//  复制结果 / 结果 → 输入 always read the full text (`prettyText`).
//
//  Memory policy (user requirement): closing the window drops EVERYTHING —
//  the AppDelegate owner nils the whole controller (`onClosed`), and the
//  controller clears its texts and tree root beforehand, so a huge JSON
//  never lingers in memory after the window is gone.
//

import AppKit

/// One lazily-populated outline node wrapping a parsed JSON value.
/// Wrappers are built branch-by-branch in `ensureChildren` (called by the
/// outline only when a branch is about to be shown/expanded), so unfolded
/// branches cost nothing.
private final class JSONNode {
    enum Kind {
        case string, number, bool, nullValue, array, dictionary
    }

    let key: String?
    let value: Any
    let kind: Kind

    private var cachedChildren: [JSONNode]?
    var children: [JSONNode] {
        if let cachedChildren { return cachedChildren }
        let built: [JSONNode]
        switch value {
        case let dictionary as [String: Any]:
            built = dictionary.map { JSONNode(key: $0.key, value: $0.value) }
                .sorted { $0.key ?? "" < $1.key ?? "" }
        case let array as [Any]:
            built = array.enumerated().map { JSONNode(key: "\($0.offset)", value: $0.element) }
        default:
            built = []
        }
        cachedChildren = built
        return built
    }

    var isExpandable: Bool {
        switch value {
        case is [String: Any], is [Any]: return true
        default: return false
        }
    }

    /// "12 项" / "3 个键" summary shown on collapsed container rows.
    var countText: String {
        switch value {
        case let array as [Any]:
            return "\(array.count) 项"
        case let dictionary as [String: Any]:
            return "\(dictionary.count) 个键"
        default:
            return ""
        }
    }

    init(key: String?, value: Any) {
        self.key = key
        self.value = value
        if let number = value as? NSNumber {
            // JSON true/false arrive as CFBoolean-typed NSNumbers; every other
            // number (int/float) is a plain .number.
            kind = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool : .number
        } else if value is String {
            kind = .string
        } else if value is NSNull {
            kind = .nullValue
        } else if value is [Any] {
            kind = .array
        } else if value is [String: Any] {
            kind = .dictionary
        } else {
            kind = .string
        }
    }
}

final class DevToolWindowController: NSWindowController {
    /// Explicit frame persistence (TranslationWindow/QRWindow pattern).
    private static let frameKey = "jjtype.devToolWindowFrame"

    /// Fired when the window is closed: the AppDelegate owner nils its
    /// reference so the window, the texts and the JSON tree all deallocate
    /// (memory requirement — a big JSON never survives a closed window).
    var onClosed: (() -> Void)?

    // TextKit 2 views: layout is lazy/estimated, so assigning a multi-MB
    // document no longer forces a full 2-million-point layout on the main
    // thread (TextKit 1 did — that was the multi-second freeze on big JSON).
    private let inputTextView = NSTextView(usingTextLayoutManager: true)
    private let resultTextView = NSTextView(usingTextLayoutManager: true)

    // Top-level mode: 转换 (the original JSON/Base64/URI/hash/Naming tools)
    // vs 文本 (文本处理 / 正则测试 / 文本对比).
    private let modeControl = NSSegmentedControl(
        labels: ["转换", "文本"], trackingMode: .selectOne, target: nil, action: nil)
    private let converterContainer = NSView()
    private let textPanel = DevToolTextPanel()

    // JSON tree result.
    private let outlineView = NSOutlineView()
    private var treeRoot: JSONNode?
    /// Full text of the last transform — the AUTHORITATIVE copy/swap source.
    /// The text view may lag behind it (see `resultTextStale`), so copy/swap
    /// never read the view when the full document is what the user asked for.
    private var prettyText: String = ""
    /// True while `resultTextView` does not yet show `prettyText`: a transform
    /// that finishes in tree mode skips the text assignment entirely and the
    /// document is filled in when 文本 is opened.
    private var resultTextStale = false

    private let jsonPrettyButton = Theme.button("格式化", symbol: "increase.indent")
    private let jsonMinifyButton = Theme.button("压缩", symbol: "decrease.indent")
    private let jsonToStringButton = Theme.button("转字符串", symbol: "text.quote")
    private let stringToJsonButton = Theme.button("转JSON", symbol: "curlybraces")
    private let base64EncodeButton = Theme.button("编码", symbol: "arrow.up.forward")
    private let base64DecodeButton = Theme.button("解码", symbol: "arrow.down.backward")
    private let uriEncodeButton = Theme.button("编码", symbol: "link")
    private let uriDecodeButton = Theme.button("解码", symbol: "link.badge.plus")
    private let hashMD5Button = Theme.button("MD5", symbol: "number")
    private let hashSHA1Button = Theme.button("SHA1", symbol: "number")
    private let hashSHA256Button = Theme.button("SHA256", symbol: "number.square")
    private let timestampButton = Theme.button("时间戳", symbol: "clock.arrow.circlepath")
    private let jwtButton = Theme.button("JWT 解码", symbol: "key.horizontal")
    private let namingButton = Theme.button("命名转换", symbol: "textformat.abc")
    private let urlButton = Theme.button("URL 解析", symbol: "globe")

    private let viewModeControl = NSSegmentedControl(
        labels: ["树形", "文本"], trackingMode: .selectOne, target: nil, action: nil)
    private let expandAllButton = Theme.button("全部展开", symbol: "chevron.down.square")
    private let collapseAllButton = Theme.button("全部折叠", symbol: "chevron.up.square")
    private let copyResultButton = Theme.primaryButton("复制结果", symbol: "doc.on.doc")
    private let swapButton = Theme.button("结果 → 输入", symbol: "arrow.uturn.down")
    private let statusLabel = NSTextField(labelWithString: "")

    /// The window only owns rendering; every conversion lives in
    /// `DevToolTransforms` so it stays testable without AppKit.
    private typealias Transform = DevToolTransforms.Kind

    convenience init() {
        let content = DevToolContentView(frame: NSRect(x: 0, y: 0, width: 600, height: 700))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 开发工具"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // Same level as the translation window: other apps' windows can cover
        // the tool; ⌥J's present() activates the app to raise it. It stays on
        // the Space it was opened on, though — `.canJoinAllSpaces` cloned it
        // onto every Space, so it appeared on screens the user never opened it
        // from. `.moveToActiveSpace` still brings it over when ⌥J is pressed
        // somewhere else.
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.minSize = NSSize(width: 560, height: 620)
        self.init(window: window)
        window.contentViewController = NSViewController()
        window.contentViewController?.view = content
        content.controller = self
        buildLayout(in: content)

        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 50, savedRect.height > 50 {
            window.setFrame(savedRect, display: false)
        } else {
            window.center()
        }
        window.setFrameAutosaveName("jjtype.devToolWindow")
        Self.clampFrameToVisibleScreen(window)
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveFrame() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveFrame() }
        }
    }

    // MARK: - Public API

    func present() {
        showWindow(nil)
        // Activate FIRST so the key-window promotion sticks over other apps.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if modeControl.selectedSegment == 1 {
            textPanel.focusActiveInput()
        } else {
            window?.makeFirstResponder(inputTextView)
        }
    }

    /// Single close path (Esc/⌘W/toggle): clears every heavy variable FIRST
    /// (texts + tree), then hides and tells the owner to drop the controller.
    func closeAndRelease() {
        releaseHeavyState()
        window?.orderOut(nil)
        onClosed?()
    }

    /// Red close-button path: NSWindowController is the window's default
    /// delegate, so performClose lands here. The SAME memory rule applies —
    /// the texts and the JSON tree die with the window. The ownership drop
    /// is deferred off the close call stack (deallocating the window inside
    /// windowWillClose would recurse into the close machinery).
    func windowWillClose(_ notification: Notification) {
        releaseHeavyState()
        DispatchQueue.main.async { [weak self] in self?.onClosed?() }
    }

    private func releaseHeavyState() {
        inputTextView.string = ""
        resultTextView.string = ""
        treeRoot = nil
        prettyText = ""
        resultTextStale = false
        outlineView.reloadData()
        textPanel.clear()
    }

    // MARK: - Layout

    private func buildLayout(in view: NSView) {
        inputTextView.font = Theme.mono()
        inputTextView.isRichText = false
        inputTextView.allowsUndo = true
        inputTextView.backgroundColor = .textBackgroundColor
        let inputScroll = makeRoundedScroll(for: inputTextView)

        resultTextView.font = Theme.mono()
        resultTextView.isEditable = false
        resultTextView.isSelectable = true
        resultTextView.isRichText = false
        resultTextView.backgroundColor = .textBackgroundColor
        let resultScroll = makeRoundedScroll(for: resultTextView)

        // JSON tree: plain style, reused row views, lazy branch building.
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("json"))
        outlineView.addTableColumn(column)
        outlineView.headerView = nil
        outlineView.backgroundColor = .clear
        outlineView.rowHeight = 24
        outlineView.intercellSpacing = NSSize(width: 0, height: 0)
        outlineView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outlineView.selectionHighlightStyle = .regular
        outlineView.dataSource = self
        outlineView.delegate = self
        installNodeContextMenu()
        let treeScroll = makeRoundedScroll(for: outlineView)

        // Transform rows: fixed-width right-aligned label + a LEADING-pinned
        // horizontal stack of buttons. Deliberately NOT NSGridView — its
        // column stretching pushed the last JSON-row button to the far right.
        let bindings: [(label: String, buttons: [(NSButton, Transform)])] = [
            ("JSON", [(jsonPrettyButton, .jsonPretty), (jsonMinifyButton, .jsonMinify),
                      (jsonToStringButton, .jsonToString), (stringToJsonButton, .stringToJson)]),
            ("Base64", [(base64EncodeButton, .base64Encode), (base64DecodeButton, .base64Decode)]),
            ("URI", [(uriEncodeButton, .uriEncode), (uriDecodeButton, .uriDecode)]),
            ("哈希", [(hashMD5Button, .hashMD5), (hashSHA1Button, .hashSHA1),
                    (hashSHA256Button, .hashSHA256)]),
            ("解析", [(jwtButton, .jwt), (timestampButton, .timestamp),
                    (namingButton, .naming), (urlButton, .url)]),
        ]
        var rows: [NSView] = []
        for (label, rowButtons) in bindings {
            let labelField = Theme.formLabel(label)
            labelField.alignment = .right
            labelField.translatesAutoresizingMaskIntoConstraints = false
            // Fixed 52 pt keeps every row's buttons on the same left edge; the
            // four-character rows ("Base64") need a bit more than 44.
            labelField.widthAnchor.constraint(equalToConstant: 52).isActive = true
            var views: [NSView] = [labelField]
            for (button, transform) in rowButtons {
                button.target = self
                button.action = #selector(transformClicked(_:))
                button.tag = Transform.allCases.firstIndex(of: transform) ?? 0
                // Small chips: four buttons + label must fit the minimum
                // window width without pushing the last one out of the card.
                button.controlSize = .small
                button.font = .systemFont(ofSize: 12)
                views.append(button)
            }
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            rows.append(row)
        }
        let grid = NSStackView(views: rows)
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false

        viewModeControl.target = self
        viewModeControl.action = #selector(viewModeChanged(_:))
        viewModeControl.segmentStyle = .rounded
        viewModeControl.selectedSegment = 0

        expandAllButton.target = self
        expandAllButton.action = #selector(expandAllClicked)
        expandAllButton.controlSize = .small
        collapseAllButton.target = self
        collapseAllButton.action = #selector(collapseAllClicked)
        collapseAllButton.controlSize = .small

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        copyResultButton.target = self
        copyResultButton.action = #selector(copyResultClicked)
        copyResultButton.isEnabled = false
        swapButton.target = self
        swapButton.action = #selector(swapClicked)
        swapButton.isEnabled = false
        let actionRow = NSStackView(views: [viewModeControl, expandAllButton,
                                            collapseAllButton, copyResultButton, swapButton])
        actionRow.spacing = 10

        let inputCard = Theme.card()
        inputCard.content.addArrangedSubview(sectionLabel("输入"))
        inputCard.content.addArrangedSubview(inputScroll)
        inputCard.content.addArrangedSubview(grid)

        // Result area: the tree and text scrollers STACK INSIDE ONE container
        // (same frame, one visible) — the card's arranged rows never change
        // with the mode switch, so NSStackView's hidden-view quirks cannot
        // leave blank space.
        let resultContainer = NSView()
        resultContainer.translatesAutoresizingMaskIntoConstraints = false
        [treeScroll, resultScroll].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            resultContainer.addSubview($0)
        }
        NSLayoutConstraint.activate([
            treeScroll.leadingAnchor.constraint(equalTo: resultContainer.leadingAnchor),
            treeScroll.trailingAnchor.constraint(equalTo: resultContainer.trailingAnchor),
            treeScroll.topAnchor.constraint(equalTo: resultContainer.topAnchor),
            treeScroll.bottomAnchor.constraint(equalTo: resultContainer.bottomAnchor),
            resultScroll.leadingAnchor.constraint(equalTo: resultContainer.leadingAnchor),
            resultScroll.trailingAnchor.constraint(equalTo: resultContainer.trailingAnchor),
            resultScroll.topAnchor.constraint(equalTo: resultContainer.topAnchor),
            resultScroll.bottomAnchor.constraint(equalTo: resultContainer.bottomAnchor),
        ])

        let resultCard = Theme.card()
        resultCard.content.addArrangedSubview(sectionLabel("结果"))
        resultCard.content.addArrangedSubview(resultContainer)
        resultCard.content.addArrangedSubview(actionRow)
        resultCard.content.addArrangedSubview(statusLabel)

        // Manual vertical assembly (NOT a single NSStackView): the input card
        // hugs its content, the RESULT card stretches to the window bottom —
        // growing the window grows the JSON tree area, nothing else.
        modeControl.segmentStyle = .rounded
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))
        modeControl.translatesAutoresizingMaskIntoConstraints = false

        converterContainer.translatesAutoresizingMaskIntoConstraints = false
        converterContainer.addSubview(inputCard)
        converterContainer.addSubview(resultCard)

        view.addSubview(modeControl)
        view.addSubview(converterContainer)
        view.addSubview(textPanel)
        textPanel.isHidden = true

        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            modeControl.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            converterContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            converterContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            converterContainer.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 6),
            converterContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            textPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            textPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            textPanel.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 10),
            textPanel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),

            inputCard.leadingAnchor.constraint(equalTo: converterContainer.leadingAnchor, constant: 16),
            inputCard.trailingAnchor.constraint(equalTo: converterContainer.trailingAnchor, constant: -16),
            inputCard.topAnchor.constraint(equalTo: converterContainer.topAnchor),

            resultCard.leadingAnchor.constraint(equalTo: converterContainer.leadingAnchor, constant: 16),
            resultCard.trailingAnchor.constraint(equalTo: converterContainer.trailingAnchor, constant: -16),
            resultCard.topAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: 14),
            resultCard.bottomAnchor.constraint(equalTo: converterContainer.bottomAnchor, constant: -12),

            inputScroll.widthAnchor.constraint(
                equalTo: inputCard.widthAnchor, constant: -Theme.cardPadding * 2),
            inputScroll.heightAnchor.constraint(equalToConstant: 140),
            grid.widthAnchor.constraint(
                lessThanOrEqualTo: inputCard.widthAnchor, constant: -Theme.cardPadding * 2),

            resultContainer.widthAnchor.constraint(
                equalTo: resultCard.widthAnchor, constant: -Theme.cardPadding * 2),
            // Floor height; every extra pixel of window height lands here
            // (vertical hugging 1 → the stack gives the container all slack).
            resultContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            actionRow.leadingAnchor.constraint(
                equalTo: resultCard.leadingAnchor, constant: Theme.cardPadding),
            statusLabel.leadingAnchor.constraint(
                equalTo: resultCard.leadingAnchor, constant: Theme.cardPadding),
        ])
        resultContainer.setContentHuggingPriority(.init(1), for: .vertical)

        // Text view starts hidden; the tree view is the default for JSON.
        applyViewMode()
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        let textMode = sender.selectedSegment == 1
        converterContainer.isHidden = textMode
        textPanel.isHidden = !textMode
        if textMode {
            textPanel.focusActiveInput()
        } else {
            window?.makeFirstResponder(inputTextView)
        }
    }

    private func makeRoundedScroll(for document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        Theme.sectionHeader(text)
    }

    /// Tree view exists only for a JSON result; everything else is text-only.
    private var treeAvailable: Bool { treeRoot != nil }

    private func applyViewMode() {
        let tree = treeAvailable && viewModeControl.selectedSegment == 0
        // Both scrollers live in the same container (constant layout) —
        // only the visibility flips.
        outlineView.enclosingScrollView?.isHidden = !tree
        resultTextView.enclosingScrollView?.isHidden = tree
        // The segmented switch (and the fold toggles) need a tree.
        viewModeControl.isEnabled = treeAvailable
        expandAllButton.isEnabled = tree
        collapseAllButton.isEnabled = tree
        if !treeAvailable {
            viewModeControl.setSelected(false, forSegment: 0)
            viewModeControl.setSelected(true, forSegment: 1)
        }
        // Fill the text view on first display instead of at transform time.
        if !tree, resultTextStale {
            resultTextView.string = prettyText
            resultTextStale = false
        }
    }

    /// Expands every branch recursively — materializes ALL lazy wrappers, so
    /// a multi-MB document can take a beat; that is the user's explicit ask.
    @objc private func expandAllClicked() {
        guard treeAvailable else { return }
        outlineView.expandItem(nil, expandChildren: true)
    }

    /// Folds everything back to just the root row.
    @objc private func collapseAllClicked() {
        guard treeAvailable else { return }
        outlineView.collapseItem(nil, collapseChildren: true)
    }

    /// Right-click on a tree row: copy the value (containers copy their whole
    /// subtree as pretty JSON; leaves copy the raw value) or the key.
    private func installNodeContextMenu() {
        let menu = NSMenu()
        let copyValue = NSMenuItem(title: "复制值", action: #selector(copyNodeValue(_:)),
                                   keyEquivalent: "")
        copyValue.target = self
        let copySubtree = NSMenuItem(title: "复制子树 JSON", action: #selector(copyNodeSubtree(_:)),
                                     keyEquivalent: "")
        copySubtree.target = self
        let copyKey = NSMenuItem(title: "复制键", action: #selector(copyNodeKey(_:)),
                                 keyEquivalent: "")
        copyKey.target = self
        menu.addItem(copyValue)
        menu.addItem(copySubtree)
        menu.addItem(copyKey)
        outlineView.menu = menu
    }

    private func nodeAtClickedRow() -> JSONNode? {
        let row = outlineView.clickedRow
        guard row >= 0 else { return nil }
        return outlineView.item(atRow: row) as? JSONNode
    }

    /// Raw value copy: strings WITHOUT quotes, numbers/bools as-is.
    @objc private func copyNodeValue(_ sender: Any?) {
        guard let node = nodeAtClickedRow() else { return }
        let text: String
        switch node.kind {
        case .string:
            text = (node.value as? String) ?? ""
        case .bool:
            text = "\((node.value as? NSNumber)?.boolValue ?? false)"
        case .number:
            text = "\(node.value)"
        case .nullValue:
            text = "null"
        case .dictionary, .array:
            text = "\(node.value)"
        }
        copyTextAndToast(text)
    }

    /// Pretty JSON of the clicked (container) subtree.
    @objc private func copyNodeSubtree(_ sender: Any?) {
        guard let node = nodeAtClickedRow(),
              let data = try? JSONSerialization.data(withJSONObject: node.value,
                                                      options: [.prettyPrinted, .fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return }
        copyTextAndToast(text)
    }

    @objc private func copyNodeKey(_ sender: Any?) {
        guard let node = nodeAtClickedRow(), let key = node.key else { return }
        copyTextAndToast(key)
    }

    private func copyTextAndToast(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        CaptureToast.shared.show("已复制", symbol: "doc.on.doc")
    }

    @objc private func viewModeChanged(_ sender: NSSegmentedControl) {
        applyViewMode()
    }

    // MARK: - Transforms

    @objc private func transformClicked(_ sender: NSButton) {
        let transform = Transform.allCases[sender.tag]
        let input = inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            setStatus("请先输入内容", color: .systemRed)
            return
        }
        // Parse + serialize run OFF the main thread: a multi-MB document costs
        // real time and must never freeze the window. The result is applied
        // back on main (AppKit is main-only).
        setStatus("\(transform.displayName)处理中…", color: .secondaryLabelColor)
        setTransformButtonsEnabled(false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = DevToolTransforms.apply(transform, to: input)
            DispatchQueue.main.async {
                guard let self else { return }
                self.setTransformButtonsEnabled(true)
                self.present(result: result, transform: transform)
            }
        }
    }

    /// Applies a finished transform to the UI. Split out of `transformClicked`
    /// so the heavy work can happen on a background queue.
    private func present(result: DevToolTransforms.Result, transform: Transform) {
        guard let output = result.output else {
            setStatus("\(transform.displayName)失败：\(result.error ?? "未知错误")",
                      color: .systemRed)
            return
        }
        copyResultButton.isEnabled = true
        swapButton.isEnabled = true

        // The text view is marked stale FIRST: `applyViewMode` fills it only
        // when 文本 is the visible mode, so a tree-mode result never pays a
        // text render nobody is looking at. `prettyText` already holds the
        // full output, so 复制结果 / 结果 → 输入 never depend on the view.
        resultTextStale = true
        if let object = result.object {
            // Tree mode: root node only — branches build lazily on expand.
            treeRoot = JSONNode(key: nil, value: object)
            prettyText = output
            outlineView.reloadData()
            outlineView.expandItem(nil)
            viewModeControl.setSelected(true, forSegment: 0)
            viewModeControl.setSelected(false, forSegment: 1)
            applyViewMode()
            setStatus(statusText(for: transform, output: output, result: result,
                                 suffix: "（树形可折叠）"),
                      color: .secondaryLabelColor)
        } else {
            treeRoot = nil
            prettyText = output
            outlineView.reloadData()
            viewModeControl.setSelected(false, forSegment: 0)
            viewModeControl.setSelected(true, forSegment: 1)
            applyViewMode()
            setStatus(statusText(for: transform, output: output, result: result, suffix: ""),
                      color: .secondaryLabelColor)
        }
    }

    /// "<transform>完成 · <size> · <note>" — the note carries things like the
    /// JWT expiry or the hash algorithm, which the button title cannot.
    private func statusText(for transform: Transform, output: String,
                            result: DevToolTransforms.Result, suffix: String) -> String {
        var text = "\(transform.displayName)完成 · \(Self.sizeText(output))"
        if let note = result.note, !note.isEmpty { text += " · \(note)" }
        return text + suffix
    }

    private func setTransformButtonsEnabled(_ enabled: Bool) {
        for button in [jsonPrettyButton, jsonMinifyButton, jsonToStringButton,
                       stringToJsonButton, base64EncodeButton, base64DecodeButton,
                       uriEncodeButton, uriDecodeButton,
                       hashMD5Button, hashSHA1Button, hashSHA256Button,
                       jwtButton, timestampButton, namingButton, urlButton] {
            button.isEnabled = enabled
        }
    }

    /// Human-readable size. `String.count` walks every grapheme cluster (slow
    /// on multi-MB text); `utf8.count` is O(1) and good enough for a status.
    private static func sizeText(_ text: String) -> String {
        let bytes = text.utf8.count
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576)
        }
        if bytes >= 1024 {
            return String(format: "%.0f KB", Double(bytes) / 1024)
        }
        return "\(bytes) 字节"
    }


    // MARK: - Result actions

    @objc private func copyResultClicked() {
        // Always the full document, never the view: in tree mode the view may
        // not have been filled yet, and a truncated render must never leak
        // into the clipboard.
        let text = prettyText
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        CaptureToast.shared.show("已复制结果", symbol: "doc.on.doc")
    }

    /// Puts the result back into the input box for chained conversions.
    @objc private func swapClicked() {
        // Same rule as copy: the full document, not whatever the view shows.
        let text = prettyText
        guard !text.isEmpty else { return }
        inputTextView.string = text
        window?.makeFirstResponder(inputTextView)
        setStatus("结果已放回输入区", color: .secondaryLabelColor)
    }

    // MARK: - Private

    private func setStatus(_ text: String, color: NSColor) {
        statusLabel.textColor = color
        statusLabel.stringValue = text
    }

    private func saveFrame() {
        guard let frame = window?.frame else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameKey)
        UserDefaults.standard.synchronize()
    }

    private static func clampFrameToVisibleScreen(_ window: NSWindow) {
        let frame = window.frame
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard !screens.isEmpty else { return }
        if !screens.contains(where: { $0.intersects(frame) }) {
            window.center()
            return
        }
        let best = screens.max {
            ($0.intersection(frame).width * $0.intersection(frame).height)
                < ($1.intersection(frame).width * $1.intersection(frame).height)
        }
        guard let visible = best, visible != frame else { return }
        var clamped = frame
        clamped.origin.x = min(max(clamped.origin.x, visible.minX), visible.maxX - clamped.width)
        clamped.origin.y = min(max(clamped.origin.y, visible.minY), visible.maxY - clamped.height)
        window.setFrame(clamped, display: false)
    }
}

// MARK: - JSON outline (lazy branch building)

extension DevToolWindowController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, child index: Int,
                     ofItem item: Any?) -> Any {
        let parent = (item as? JSONNode) ?? treeRoot
        return parent?.children[index] ?? NSObject()
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        let node = (item as? JSONNode) ?? treeRoot
        guard let node, node.isExpandable else { return 0 }
        // `children` builds THIS branch's wrappers on first touch — that is
        // the whole lazy guarantee: folded branches never allocate.
        return node.children.count
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? JSONNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?,
                     item: Any) -> NSView? {
        guard let node = item as? JSONNode else { return nil }
        let cell = (outlineView.makeView(
            withIdentifier: NSUserInterfaceItemIdentifier("jsonRow"), owner: self)
            as? JSONRowView) ?? JSONRowView(frame: .zero)
        cell.configure(node: node)
        return cell
    }
}

/// One reused outline row: key label + value / summary, type-tinted.
private final class JSONRowView: NSTableCellView {
    private let keyLabel = NSTextField(labelWithString: "")
    private let valueLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("jsonRow")

        keyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        keyLabel.lineBreakMode = .byTruncatingMiddle

        valueLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.maximumNumberOfLines = 1

        let row = NSStackView(views: [keyLabel, valueLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(node: JSONNode) {
        keyLabel.stringValue = node.key.map { "\"\($0)\":" } ?? ""
        switch node.kind {
        case .dictionary, .array:
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.stringValue = node.isExpandable
                ? "\(node.kind == .dictionary ? "{…}" : "[…]") \(node.countText)"
                : ""
        case .string:
            valueLabel.textColor = .systemGreen
            if let string = node.value as? String {
                valueLabel.stringValue = "\"\(string)\""
            }
        case .number:
            valueLabel.textColor = .systemBlue
            valueLabel.stringValue = "\(node.value)"
        case .bool:
            valueLabel.textColor = .systemPurple
            valueLabel.stringValue = "\(node.value)"
        case .nullValue:
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.stringValue = "null"
        }
    }
}

/// Esc / ⌘W / ⌘Q close the window AND release its memory.
private final class DevToolContentView: NSView {
    fileprivate weak var controller: DevToolWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            controller?.closeAndRelease()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command),
           event.keyCode == 13 || event.keyCode == 12 { // W or Q
            controller?.closeAndRelease()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
