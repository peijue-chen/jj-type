//
//  APIWindowController.swift
//  jj-type
//
//  Apifox-shaped API client window:
//    - 接口管理 sidebar: searchable collection → folder → request tree, 新建
//      集合 / 文件夹 / 请求, rename/delete context menus, Postman JSON import
//    - request tabs: several requests open at once, each with its own response
//    - URL row: method + URL + 发送 / 保存 / 删除
//    - underline section tabs (Params / Body / Headers with live counts); the
//      body type is a pill row (none / form-data / x-www-form-urlencoded /
//      JSON / XML / Text / HTML / JavaScript / Binary) and a JSON body can be
//      格式化 / 压缩 in place; Params rows stay in sync with the URL query
//    - 识别 cURL sheet: paste a curl command and auto-fill the builder
//    - response: status / timing / size, JSON tree with expand-collapse or raw
//      text, and a response-headers tab
//

import AppKit
import UniformTypeIdentifiers

final class APIWindowController: NSWindowController, NSWindowDelegate, NSMenuDelegate,
                                 NSTextViewDelegate, NSSearchFieldDelegate {
    private static let frameKey = "jjtype.apiWindowFrame"
    private static let tabsKey = "jjtype.apiClient.openTabs"
    private static let jsonCellID = NSUserInterfaceItemIdentifier("apiJSONRow")
    private static let sidebarCellID = APISidebarRowView.identifier

    private enum Section: Int {
        case params = 0
        case body = 1
        case headers = 2
        case auth = 3
    }

    /// Fired when the window goes away: AppDelegate drops its reference so the
    /// controller, response tree and texts deallocate.
    var onClosed: (() -> Void)?

    // MARK: - State

    private let store = APICollectionStore()
    private var collections: [APICollection] = []
    private var treeNodes: [APITreeNode] = []

    private var tabs: [APIOpenTab] = []
    private var activeTabID: UUID?
    private var lastTabSignature = ""
    /// Previously selected sidebar row — the outline draws its own selection
    /// background, so the old row must be repainted when selection moves.
    private var sidebarSelectedRow = -1

    /// Editor state for the active tab (headers / body pairs live here so the
    /// key-value rows keep stable ids while typing).
    private var headers: [APIHeader] = []
    private var bodyMode: APIBodyMode = .none
    private var rawFormat: APIRawFormat = .text
    private var formDataFields: [APIBodyField] = []
    private var urlEncodedFields: [APIBodyField] = []
    private var paramFields: [APIBodyField] = []
    private var binaryFilePath: String?
    private var section = Section.params

    /// Response tree/text state for the active tab.
    private var responseTreeRoot: APIJSONNode?
    /// Why there is no tree for the current response (size cap), shown next to the
    /// response caption — a silently unavailable 树形 segment reads as a broken button.
    private var responseTreeNote: String?
    private var responseTab = 0      // 0 body, 1 headers
    private var responseViewMode = 0  // 0 tree, 1 text

    private var requestTask: Task<Void, Never>?
    private var requestGeneration = 0
    private var isSending = false
    private var sendingTabID: UUID?

    // MARK: - Sidebar views

    private let sidebarOutline = NSOutlineView()
    private let searchField = NSSearchField()
    private let addButton = NSButton()
    private let importButton = Theme.button("导入", symbol: "square.and.arrow.down")
    private let sidebarEmptyLabel = NSTextField(
        wrappingLabelWithString: "还没有接口\n点「＋」新建请求，或导入 Postman 集合 JSON")

    // MARK: - Request views

    private let tabBar = APIRequestTabBar()
    private let methodPopup = NSPopUpButton()
    private let urlField = NSTextField()
    private let sendButton = Theme.primaryButton("发送", symbol: "paperplane.fill")
    private let curlButton = Theme.button("识别 cURL", symbol: "terminal")
    private let exportButton = Theme.button("导出代码", symbol: "chevron.left.forwardslash.chevron.right")
    private let saveButton = Theme.button("保存", symbol: "square.and.arrow.down")
    private let deleteButton = Theme.button("删除", symbol: "trash")
    private let requestStatusLabel = NSTextField(labelWithString: "")
    private let sectionTab = APISectionTabStrip(titles: ["Params", "Body", "Headers", "Auth"])

    private let paramsContainer = NSView()
    private let paramsStack = NSStackView()
    private let paramsScroll = NSScrollView()
    private let addParamButton = Theme.button("添加参数", symbol: "plus")
    private let paramsHintLabel = NSTextField(labelWithString: "")

    private let bodyContainer = NSView()
    private let pillRow = APIBodyPillRow()
    private let formatButton = Theme.button("格式化", symbol: "wand.and.stars")
    private let minifyButton = Theme.button("压缩", symbol: "arrow.down.right.and.arrow.up.left")
    private let bodyToolbar = NSStackView()
    private let bodyKeyValueStack = NSStackView()
    private let bodyKeyValueScroll = NSScrollView()
    private let addBodyFieldButton = Theme.button("添加字段", symbol: "plus")
    private let bodyTextView = NSTextView(usingTextLayoutManager: true)
    private let bodyRawScroll = NSScrollView()
    private let binaryRow = NSStackView()
    private let binaryPathLabel = NSTextField(labelWithString: "未选择文件")
    private let bodyHintLabel = NSTextField(labelWithString: "")

    private let headersContainer = NSView()
    private let headersStack = NSStackView()
    private let headersScroll = NSScrollView()
    private let addHeaderButton = Theme.button("添加请求头", symbol: "plus")

    // MARK: - Auth / export state

    private let authStore = APIAuthStore()
    private let authContainer = NSView()
    private let authPopup = NSPopUpButton()
    private let authManageButton = Theme.button("管理配置文件…", symbol: "gearshape")
    private let authHintLabel = NSTextField(wrappingLabelWithString: "")
    /// The attached profile id for the editor (folded into `currentSpec()`).
    private var authProfileID: UUID?
    /// Export redaction default: placeholders, never the real Keychain secret.
    private var exportRedacts = true

    // MARK: - Response views

    private let responseStatusLabel = NSTextField(labelWithString: "尚未发送")
    private let responseMetaLabel = NSTextField(labelWithString: "")
    private let responseTabStrip = APISectionTabStrip(titles: ["Body", "Headers"],
                                                      showsHairline: false)
    private let viewModeControl = NSSegmentedControl(labels: ["树形", "文本"],
                                                     trackingMode: .selectOne,
                                                     target: nil, action: nil)
    private let expandAllButton = Theme.button("全部展开", symbol: "chevron.down.square")
    private let collapseAllButton = Theme.button("全部折叠", symbol: "chevron.up.square")
    private let copyResponseButton = Theme.button("复制", symbol: "doc.on.doc")
    private let responseOutline = NSOutlineView()
    /// Right-click menu over a response JSON row (kept as a property so the
    /// shared `menuNeedsUpdate` can tell it apart from the sidebar menu).
    private let responseContextMenu = NSMenu()
    private let responseTextView = NSTextView(usingTextLayoutManager: true)
    private let responseEmptyLabel = NSTextField(wrappingLabelWithString: "发送请求后，响应会显示在这里")
    private let loadingSpinner = NSProgressIndicator()
    private let responseEmptyStack = NSStackView()

    // MARK: - cURL sheet

    private var curlSheetWindow: NSWindow?
    private let curlTextView = NSTextView(usingTextLayoutManager: true)
    private let curlStatusLabel = NSTextField(wrappingLabelWithString: "")

    // MARK: - Init

    convenience init() {
        let content = APIContentView(frame: NSRect(x: 0, y: 0, width: 1180, height: 800))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType API 请求"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // Same level as the translation window: other apps' windows can cover
        // the request window; ⌥A's present() activates the app to raise it.
        window.level = .normal
        // The window belongs to the Space it was opened on. `.canJoinAllSpaces`
        // cloned it onto every Space, so it kept appearing on screens the user
        // never opened it from; `.moveToActiveSpace` still makes ⌥A work from
        // anywhere — the window is summoned TO the current Space instead.
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.minSize = NSSize(width: 1000, height: 620)
        window.tabbingMode = .disallowed
        self.init(window: window)
        let root = APIPaneViewController(view: content)
        window.contentViewController = root
        content.controller = self
        buildLayout(in: content, root: root)

        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 50, savedRect.height > 50 {
            window.setFrame(savedRect, display: false)
        } else {
            window.center()
        }
        window.setFrameAutosaveName("jjtype.apiWindow")
        Self.clampFrameToVisibleScreen(window)
        collections = store.loadCollections()
        rebuildSidebar()
        restoreTabs()
        // Frame persistence goes through the window DELEGATE rather than
        // `addObserver(forName:object:)`: the block-based API retains the
        // observed window, so a controller released on close would leak its
        // whole view tree, and a `queue: .main` observer block must not call
        // `MainActor.assumeIsolated` synchronously on this toolchain. Installed
        // LAST because setup itself moves the window (restore → autosave →
        // clamp), and a resize notification during that window would persist a
        // pre-restore frame before the saved one is ever applied.
        window.delegate = self
    }

    // MARK: - Public API

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(urlField)
    }

    func closeAndRelease() {
        if let sheet = curlSheetWindow {
            window?.endSheet(sheet)
            curlSheetWindow = nil
        }
        releaseHeavyState()
        window?.orderOut(nil)
        onClosed?()
    }

    func windowWillClose(_ notification: Notification) {
        // AppKit fires this BEFORE the close animation finishes, and the shrinking window
        // keeps emitting move/resize callbacks — without the latch the animation's end
        // geometry would overwrite the good rect.
        persistsFrame = false
        releaseHeavyState()
        DispatchQueue.main.async { [weak self] in self?.onClosed?() }
    }

    func windowDidMove(_ notification: Notification) { saveFrame() }

    func windowDidResize(_ notification: Notification) { saveFrame() }

    private func releaseHeavyState() {
        commitActiveTab()
        persistTabs()
        if let tab = activeTab() {
            store.saveLastRequest(tab.spec)
        }
        requestTask?.cancel()
        requestTask = nil
        requestGeneration += 1
        responseTreeRoot = nil
        responseOutline.reloadData()
        responseTextView.string = ""
        curlSheetWindow = nil
    }

    // MARK: - Layout

    private func buildLayout(in content: APIContentView, root: NSViewController) {
        let outer = NSSplitViewController()
        outer.splitView.isVertical = true
        outer.splitView.dividerStyle = .thin
        outer.splitView.autosaveName = "jjtype.apiSplit.outer"
        let sidebarItem = NSSplitViewItem(viewController: buildSidebarPane())
        sidebarItem.minimumThickness = 210
        sidebarItem.maximumThickness = 460
        sidebarItem.canCollapse = false
        sidebarItem.holdingPriority = .defaultHigh
        let detailItem = NSSplitViewItem(viewController: buildDetailPane())
        detailItem.minimumThickness = 560
        outer.addSplitViewItem(sidebarItem)
        outer.addSplitViewItem(detailItem)

        root.addChild(outer)
        // MUST embed `outer.view`: on macOS 26 the split view is a subview of the
        // controller's view, not the view itself, so adding `outer.splitView`
        // re-parents it away from its controller and no pane is ever installed
        // (the window renders completely empty).
        let outerSplit = outer.view
        content.addSubview(outerSplit)
        outerSplit.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            outerSplit.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            outerSplit.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            outerSplit.topAnchor.constraint(equalTo: content.topAnchor),
            outerSplit.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        resetResponseUI()
        updateSectionCounts()
    }

    private func buildSidebarPane() -> NSViewController {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.wantsLayer = true
        pane.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor

        let title = NSTextField(labelWithString: "接口管理")
        title.font = .systemFont(ofSize: 13, weight: .bold)

        addButton.isBordered = false
        addButton.bezelStyle = .inline
        addButton.focusRingType = .none
        addButton.image = NSImage(systemSymbolName: "plus.square.on.square",
                                  accessibilityDescription: "新建")
        addButton.imagePosition = .imageOnly
        addButton.contentTintColor = .secondaryLabelColor
        addButton.toolTip = "新建请求 / 集合 / 文件夹"
        addButton.target = self
        addButton.action = #selector(sidebarAddClicked(_:))
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        addButton.heightAnchor.constraint(equalToConstant: 20).isActive = true

        importButton.target = self
        importButton.action = #selector(importClicked)
        importButton.toolTip = "导入 Postman 集合 JSON（或简单的请求数组 JSON）"
        makeSmall(importButton)

        let headerRow = NSStackView(views: [title, spacerView(), addButton, importButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "搜索接口名称 / URL / 方法"
        searchField.font = .systemFont(ofSize: 12)
        searchField.controlSize = .small
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        configureSidebarOutline()
        let listScroll = makeRoundedScroll(for: sidebarOutline)

        sidebarEmptyLabel.font = Theme.caption()
        sidebarEmptyLabel.textColor = .secondaryLabelColor
        sidebarEmptyLabel.alignment = .center
        sidebarEmptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let listContainer = NSView()
        listContainer.translatesAutoresizingMaskIntoConstraints = false
        listContainer.addSubview(listScroll)
        listContainer.addSubview(sidebarEmptyLabel)
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            listScroll.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor),
            listScroll.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor),
            listScroll.topAnchor.constraint(equalTo: listContainer.topAnchor),
            listScroll.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),
            sidebarEmptyLabel.centerXAnchor.constraint(equalTo: listContainer.centerXAnchor),
            sidebarEmptyLabel.centerYAnchor.constraint(equalTo: listContainer.centerYAnchor),
            sidebarEmptyLabel.widthAnchor.constraint(lessThanOrEqualTo: listContainer.widthAnchor,
                                                     constant: -20),
        ])
        listContainer.setContentHuggingPriority(.init(1), for: .vertical)

        for view in [headerRow, searchField, listContainer] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            headerRow.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 12),
            headerRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            headerRow.topAnchor.constraint(equalTo: pane.topAnchor, constant: 14),

            searchField.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            searchField.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            searchField.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 8),

            listContainer.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 6),
            listContainer.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -6),
            listContainer.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            listContainer.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -8),
        ])
        return APIPaneViewController(view: pane)
    }

    private func configureSidebarOutline() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("apiSidebar"))
        sidebarOutline.addTableColumn(column)
        sidebarOutline.outlineTableColumn = column
        sidebarOutline.headerView = nil
        sidebarOutline.backgroundColor = .clear
        sidebarOutline.rowHeight = 26
        sidebarOutline.intercellSpacing = NSSize(width: 0, height: 1)
        sidebarOutline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        sidebarOutline.indentationPerLevel = 10
        sidebarOutline.autoresizesOutlineColumn = false
        sidebarOutline.selectionHighlightStyle = .none
        sidebarOutline.dataSource = self
        sidebarOutline.delegate = self
        sidebarOutline.allowsEmptySelection = true
        let menu = NSMenu()
        menu.delegate = self
        sidebarOutline.menu = menu
    }

    private func buildDetailPane() -> NSViewController {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        tabBar.onSelect = { [weak self] id in self?.switchTab(to: id) }
        tabBar.onClose = { [weak self] id in self?.closeTab(id: id) }
        tabBar.onTabMenu = { [weak self] id in self?.showTabMenu(for: id) }
        tabBar.onNewTab = { [weak self] in self?.newTab() }
        tabBar.onNewTabMenu = { [weak self] in self?.showTabNewMenu() }

        configureURLRow()
        configureSectionTabs()

        let inner = NSSplitViewController()
        inner.splitView.isVertical = false
        inner.splitView.dividerStyle = .thin
        inner.splitView.autosaveName = "jjtype.apiSplit.inner"
        let requestItem = NSSplitViewItem(viewController: buildRequestPane())
        requestItem.minimumThickness = 190
        let responseItem = NSSplitViewItem(viewController: buildResponsePane())
        responseItem.minimumThickness = 150
        inner.addSplitViewItem(requestItem)
        inner.addSplitViewItem(responseItem)

        // The detail controller owns the inner split so AppKit keeps it (and its
        // child view controllers) alive for the window's lifetime.
        let detail = APIPaneViewController(view: pane)
        detail.addChild(inner)
        pane.addSubview(tabBar)
        let innerSplit = inner.view
        pane.addSubview(innerSplit)
        innerSplit.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tabBar.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            tabBar.topAnchor.constraint(equalTo: pane.topAnchor),

            innerSplit.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            innerSplit.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -14),
            innerSplit.topAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: 4),
            innerSplit.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -6),
        ])
        return detail
    }

    /// Collapses a pasted multi-line string into one line (a copied curl block
    /// otherwise wraps the URL field and blows up the request row).
    private static func oneLine(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func configureURLRow() {
        methodPopup.addItems(withTitles: HTTPMethod.allCases.map(\.rawValue))
        // Method names carry their own colour (green GET, red DELETE, …) so the
        // popup reads as the Apifox method chip rather than a neutral control.
        for title in methodPopup.itemTitles {
            guard let item = methodPopup.item(at: methodPopup.indexOfItem(withTitle: title)),
                  let method = HTTPMethod(rawValue: title) else { continue }
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: APIMethodStyle.color(method),
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .bold),
                ])
        }
        methodPopup.selectItem(withTitle: HTTPMethod.get.rawValue)
        methodPopup.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        methodPopup.target = self
        methodPopup.action = #selector(methodChanged)
        methodPopup.translatesAutoresizingMaskIntoConstraints = false
        methodPopup.widthAnchor.constraint(equalToConstant: 96).isActive = true

        urlField.placeholderString = "输入请求 URL，例如 https://api.example.com/users?page=1"
        urlField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        urlField.bezelStyle = .roundedBezel
        // A pasted multi-line URL (very common with copied curl output) would
        // otherwise wrap and grow the field to 100+ pt, blowing up the row.
        urlField.usesSingleLineMode = true
        urlField.cell?.wraps = false
        urlField.cell?.isScrollable = true
        urlField.maximumNumberOfLines = 1
        urlField.lineBreakMode = .byTruncatingTail
        urlField.target = self
        urlField.action = #selector(urlFieldSubmitted)
        urlField.delegate = self
        urlField.translatesAutoresizingMaskIntoConstraints = false
        urlField.setContentHuggingPriority(.init(1), for: .horizontal)
        urlField.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        sendButton.target = self
        sendButton.action = #selector(sendClicked)
        curlButton.target = self
        curlButton.action = #selector(openCurlSheet)
        curlButton.toolTip = "粘贴 curl 命令，自动填入请求方法、URL、请求头和请求体"
        exportButton.target = self
        exportButton.action = #selector(exportClicked)
        exportButton.toolTip = "将当前请求（含鉴权）导出为 cURL / Python / JavaScript"
        saveButton.target = self
        saveButton.action = #selector(saveRequestClicked)
        saveButton.toolTip = "保存当前请求（另存为请右键标签栏）"
        deleteButton.target = self
        deleteButton.action = #selector(deleteRequestClicked)
        deleteButton.toolTip = "从集合中删除当前请求"
        makeSmall(curlButton)
        makeSmall(exportButton)
        makeSmall(saveButton)
        makeSmall(deleteButton)

        requestStatusLabel.font = Theme.caption()
        requestStatusLabel.textColor = .secondaryLabelColor
        requestStatusLabel.lineBreakMode = .byTruncatingTail
        requestStatusLabel.maximumNumberOfLines = 1
        requestStatusLabel.isHidden = true
        requestStatusLabel.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureSectionTabs() {
        sectionTab.onSelect = { [weak self] index in
            guard let self else { return }
            self.section = Section(rawValue: index) ?? .params
            self.applySectionVisibility()
        }
        sectionTab.update(counts: [0, 0, 0, 0])
    }

    private func buildRequestPane() -> NSViewController {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        let requestRow = NSStackView(views: [methodPopup, urlField, sendButton,
                                             curlButton, exportButton, saveButton, deleteButton])
        requestRow.orientation = .horizontal
        requestRow.alignment = .centerY
        requestRow.spacing = 8
        requestRow.translatesAutoresizingMaskIntoConstraints = false

        buildParamsSection()
        buildBodySection()
        buildHeadersSection()
        buildAuthSection()

        let sectionHost = NSView()
        sectionHost.translatesAutoresizingMaskIntoConstraints = false
        for container in [paramsContainer, bodyContainer, headersContainer, authContainer] {
            container.translatesAutoresizingMaskIntoConstraints = false
            sectionHost.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: sectionHost.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: sectionHost.trailingAnchor),
                container.topAnchor.constraint(equalTo: sectionHost.topAnchor),
                container.bottomAnchor.constraint(equalTo: sectionHost.bottomAnchor),
            ])
        }

        for view in [requestRow, requestStatusLabel, sectionTab, sectionHost] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            requestRow.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            requestRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            requestRow.topAnchor.constraint(equalTo: pane.topAnchor, constant: 10),

            requestStatusLabel.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            requestStatusLabel.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            requestStatusLabel.topAnchor.constraint(equalTo: requestRow.bottomAnchor, constant: 4),

            sectionTab.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            sectionTab.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            sectionTab.topAnchor.constraint(equalTo: requestStatusLabel.bottomAnchor, constant: 4),

            sectionHost.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            sectionHost.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            sectionHost.topAnchor.constraint(equalTo: sectionTab.bottomAnchor, constant: 8),
            sectionHost.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -4),
        ])
        applySectionVisibility()
        return APIPaneViewController(view: pane)
    }

    private func buildParamsSection() {
        let header = APIKeyValueHeaderRow(keyTitle: "参数名", valueTitle: "参数值")
        addFieldRows(paramsStack, into: paramsScroll, header: header)

        paramsHintLabel.font = Theme.caption()
        paramsHintLabel.textColor = .secondaryLabelColor
        paramsHintLabel.lineBreakMode = .byTruncatingTail
        paramsHintLabel.stringValue = "参数与 URL 查询串双向同步"

        addParamButton.target = self
        addParamButton.action = #selector(addParamClicked)
        makeSmall(addParamButton)

        let toolbar = NSStackView(views: [paramsHintLabel, spacerView(), addParamButton])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8

        arrangeSection(paramsContainer, top: paramsScroll, bottom: toolbar)
    }

    private func buildBodySection() {
        pillRow.setPills(APIBodyPill.allCases)
        pillRow.onSelect = { [weak self] pill in self?.bodyPillChosen(pill) }

        formatButton.target = self
        formatButton.action = #selector(formatBodyClicked)
        minifyButton.target = self
        minifyButton.action = #selector(minifyBodyClicked)
        makeSmall(formatButton)
        makeSmall(minifyButton)
        addBodyFieldButton.target = self
        addBodyFieldButton.action = #selector(addBodyFieldClicked)
        makeSmall(addBodyFieldButton)

        bodyToolbar.orientation = .horizontal
        bodyToolbar.alignment = .centerY
        bodyToolbar.spacing = 6
        for view in [pillRow, spacerView(), formatButton, minifyButton, addBodyFieldButton] {
            bodyToolbar.addArrangedSubview(view)
        }

        let header = APIKeyValueHeaderRow(keyTitle: "字段名", valueTitle: "字段值")
        addFieldRows(bodyKeyValueStack, into: bodyKeyValueScroll, header: header)

        bodyTextView.font = Theme.mono()
        bodyTextView.isRichText = false
        bodyTextView.allowsUndo = true
        bodyTextView.backgroundColor = .textBackgroundColor
        bodyTextView.isAutomaticQuoteSubstitutionEnabled = false
        bodyTextView.isAutomaticDashSubstitutionEnabled = false
        bodyTextView.isAutomaticTextReplacementEnabled = false
        bodyTextView.isAutomaticSpellingCorrectionEnabled = false
        bodyTextView.textContainerInset = NSSize(width: 6, height: 6)
        bodyTextView.delegate = self
        prepareEditor(bodyTextView)
        configureRoundedScroll(bodyRawScroll, document: bodyTextView)

        let chooseBinaryButton = Theme.button("选择文件…", symbol: "folder")
        chooseBinaryButton.target = self
        chooseBinaryButton.action = #selector(chooseBinaryFileClicked)
        makeSmall(chooseBinaryButton)
        binaryPathLabel.font = Theme.mono()
        binaryPathLabel.textColor = .secondaryLabelColor
        binaryPathLabel.lineBreakMode = .byTruncatingMiddle
        binaryPathLabel.maximumNumberOfLines = 1
        binaryPathLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        binaryRow.addArrangedSubview(chooseBinaryButton)
        binaryRow.addArrangedSubview(binaryPathLabel)
        binaryRow.orientation = .horizontal
        binaryRow.alignment = .centerY
        binaryRow.spacing = 8
        binaryRow.translatesAutoresizingMaskIntoConstraints = false

        bodyHintLabel.font = Theme.caption()
        bodyHintLabel.textColor = .secondaryLabelColor
        bodyHintLabel.lineBreakMode = .byTruncatingTail

        let bodyHost = NSView()
        bodyHost.translatesAutoresizingMaskIntoConstraints = false
        for view in [bodyKeyValueScroll, bodyRawScroll, binaryRow, bodyHintLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bodyHost.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bodyKeyValueScroll.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            bodyKeyValueScroll.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            bodyKeyValueScroll.topAnchor.constraint(equalTo: bodyHost.topAnchor),
            bodyKeyValueScroll.bottomAnchor.constraint(equalTo: bodyHintLabel.topAnchor, constant: -6),

            bodyRawScroll.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            bodyRawScroll.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            bodyRawScroll.topAnchor.constraint(equalTo: bodyHost.topAnchor),
            bodyRawScroll.bottomAnchor.constraint(equalTo: bodyHintLabel.topAnchor, constant: -6),

            binaryRow.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            binaryRow.topAnchor.constraint(equalTo: bodyHost.topAnchor, constant: 4),

            bodyHintLabel.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            bodyHintLabel.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            bodyHintLabel.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor),
        ])

        arrangeSection(bodyContainer, top: bodyToolbar, bottom: bodyHost, topGap: 0)
    }

    private func buildHeadersSection() {
        let header = APIKeyValueHeaderRow(keyTitle: "Header", valueTitle: "值")
        addFieldRows(headersStack, into: headersScroll, header: header)

        addHeaderButton.target = self
        addHeaderButton.action = #selector(addHeaderClicked)
        makeSmall(addHeaderButton)

        let toolbar = NSStackView(views: [
            inlineHint("留空 Content-Type 时按请求体类型自动补全"),
            spacerView(), addHeaderButton,
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8

        arrangeSection(headersContainer, top: headersScroll, bottom: toolbar)
    }

    // MARK: - Auth section

    private func buildAuthSection() {
        authPopup.translatesAutoresizingMaskIntoConstraints = false
        authPopup.widthAnchor.constraint(equalToConstant: 220).isActive = true
        authPopup.target = self
        authPopup.action = #selector(authPopupChosen)

        authManageButton.target = self
        authManageButton.action = #selector(manageAuthClicked)
        makeSmall(authManageButton)

        authHintLabel.font = Theme.body()
        authHintLabel.textColor = .secondaryLabelColor
        authHintLabel.lineBreakMode = .byWordWrapping
        authHintLabel.translatesAutoresizingMaskIntoConstraints = false

        let controls = NSStackView(views: [authPopup, authManageButton, spacerView()])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 10
        controls.translatesAutoresizingMaskIntoConstraints = false

        let block = NSStackView(views: [controls, authHintLabel])
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 10
        block.translatesAutoresizingMaskIntoConstraints = false
        authHintLabel.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true

        let toolbar = NSStackView(views: [
            inlineHint("鉴权配置文件的密钥只保存在钥匙串，导出的代码默认用占位符"),
            spacerView(),
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8

        arrangeSection(authContainer, top: block, bottom: toolbar)
        rebuildAuthSection()
    }

    /// Rebuilds the profile popup so it tracks added / renamed / deleted profiles,
    /// then reconciles the attached id (a deleted profile drops to 无鉴权).
    private func rebuildAuthSection() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(NSMenuItem(title: "无鉴权", action: nil, keyEquivalent: ""))
        for meta in authStore.profiles {
            let item = NSMenuItem(title: meta.name.isEmpty ? "未命名" : meta.name,
                                  action: nil, keyEquivalent: "")
            item.representedObject = meta.id
            menu.addItem(item)
        }
        authPopup.menu = menu

        if let id = authProfileID, !authStore.profiles.contains(where: { $0.id == id }) {
            authProfileID = nil
            activeTab()?.spec.authProfileID = nil
        }
        if let id = authProfileID,
           let index = menu.items.firstIndex(where: { ($0.representedObject as? UUID) == id }) {
            authPopup.selectItem(at: index)
        } else {
            authPopup.selectItem(at: 0)
        }
        updateAuthHint()
    }

    private func updateAuthHint() {
        guard let id = authProfileID else {
            authHintLabel.stringValue = "当前请求不附加鉴权。选择一种方式即可复用一套凭证。"
            return
        }
        guard let profile = authStore.fullProfile(id: id) else {
            authHintLabel.stringValue = "所引用的配置文件已删除，请重新选择。"
            return
        }
        let injections = APIAuthResolver.injections(profile)
        if injections.isEmpty {
            authHintLabel.stringValue = "「\(profile.name)」尚未填写密钥，暂不会注入任何内容。"
        } else {
            let names = injections.map { injection in
                injection.target == .header ? "\(injection.name)（请求头）" : "\(injection.name)（查询参数）"
            }
            authHintLabel.stringValue = "将注入：" + names.joined(separator: "、")
        }
    }

    @objc private func authPopupChosen() {
        guard activeTab() != nil else { return }
        authProfileID = authPopup.selectedItem?.representedObject as? UUID
        commitActiveTab()
        updateSectionCounts()
        updateAuthHint()
    }

    @objc private func manageAuthClicked() {
        commitActiveTab()
        APIAuthWindowController.present(over: window) { [weak self] in
            guard let self else { return }
            self.rebuildAuthSection()
            self.updateSectionCounts()
            self.reloadTabs()
        }
    }

    // MARK: - Export as code

    @objc private func exportClicked() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let redact = NSMenuItem(title: "密钥用占位符", action: #selector(toggleExportRedaction),
                                keyEquivalent: "")
        redact.target = self
        redact.state = exportRedacts ? .on : .off
        redact.toolTip = "默认开启：导出内容不含真实密钥。关闭后密钥会被内联进代码。"
        menu.addItem(redact)
        menu.addItem(.separator())

        for (index, language) in APIExportLanguage.allCases.enumerated() {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let copyItem = NSMenuItem(title: "复制", action: #selector(exportMenuAction(_:)), keyEquivalent: "")
            copyItem.target = self
            copyItem.tag = index * 2
            let saveItem = NSMenuItem(title: "保存为文件…", action: #selector(exportMenuAction(_:)), keyEquivalent: "")
            saveItem.target = self
            saveItem.tag = index * 2 + 1
            submenu.addItem(copyItem)
            submenu.addItem(saveItem)
            let parent = NSMenuItem(title: language.displayName, action: nil, keyEquivalent: "")
            parent.submenu = submenu
            menu.addItem(parent)
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: exportButton.bounds.height),
                   in: exportButton)
    }

    @objc private func toggleExportRedaction() {
        exportRedacts.toggle()
        setRequestStatus(exportRedacts
            ? "导出将使用占位符（不含真实密钥）"
            : "导出将包含真实密钥（复制到剪贴板时不写入剪贴板历史）",
                         color: exportRedacts ? .secondaryLabelColor : .systemOrange)
    }

    @objc private func exportMenuAction(_ sender: NSMenuItem) {
        guard activeTab() != nil else { return }
        commitActiveTab()
        let index = sender.tag / 2
        let isSave = sender.tag % 2 == 1
        guard index >= 0, index < APIExportLanguage.allCases.count else { return }
        let language = APIExportLanguage.allCases[index]
        guard let spec = activeTab()?.spec else { return }
        let injections = authStore.injections(profileID: spec.authProfileID)
        let code = APIRequestExporter.render(language, spec: spec,
                                            injections: injections, redact: exportRedacts)
        if isSave {
            saveExport(code, language: language)
        } else {
            copyExport(code, language: language)
        }
    }

    private func copyExport(_ code: String, language: APIExportLanguage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        let suffix: String
        if exportRedacts {
            suffix = "（密钥已用占位符）"
        } else {
            // An unredacted export carries a live key. Without the marker the
            // clipboard poller archives it into `index.json` on disk, which is the
            // plaintext-secret-at-rest this module keeps credentials out of.
            ClipboardHistoryService.markSensitive(pasteboard)
            suffix = "（包含真实密钥，已禁止写入剪贴板历史）"
        }
        CaptureToast.shared.show("已复制 \(language.displayName)\(suffix)", symbol: "doc.on.doc")
    }

    private func saveExport(_ code: String, language: APIExportLanguage) {
        guard let window else { return }
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension: language.fileExtension) {
            panel.allowedContentTypes = [type]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        let raw = activeTab()?.name ?? "request"
        let base = raw.components(separatedBy: CharacterSet(charactersIn: "/:\\")).last ?? "request"
        panel.nameFieldStringValue = "\(base.isEmpty ? "request" : base).\(language.fileExtension)"
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try code.write(to: url, atomically: true, encoding: .utf8)
                CaptureToast.shared.show("已保存 \(url.lastPathComponent)", symbol: "square.and.arrow.down")
            } catch {
                let alert = NSAlert()
                alert.messageText = "保存导出文件失败"
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    /// Key-value sections: header captions + a scrolling stack of rows.
    private func addFieldRows(_ stack: NSStackView, into scroll: NSScrollView, header: NSView) {
        stack.orientation = .vertical
        // `.width` (not `.leading`) so every row stretches to the pane width —
        // with `.leading` a value field keeps its intrinsic width and the
        // key-value grid looks ragged.
        stack.alignment = .width
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(header)
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            // Without a floor the document view shrinks to its content, so a
            // section with two rows paints a short bordered box instead of
            // filling the pane.
            doc.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor),
            header.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            header.topAnchor.constraint(equalTo: doc.topAnchor, constant: 2),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
        ])
    }

    /// Standard section shape: a content view filling the area plus a caption
    /// row pinned to the bottom.
    private func arrangeSection(_ container: NSView, top: NSView, bottom: NSView, topGap: CGFloat = 4) {
        top.translatesAutoresizingMaskIntoConstraints = false
        bottom.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(top)
        container.addSubview(bottom)
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            top.topAnchor.constraint(equalTo: container.topAnchor, constant: topGap),

            bottom.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            // Equality, not `>=`: with an inequality the content view (a plain
            // NSView with no intrinsic size) is free to collapse to a sliver and
            // the editor scrolls out of its own section.
            bottom.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            bottom.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    private func buildResponsePane() -> NSViewController {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        responseStatusLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        responseStatusLabel.textColor = .secondaryLabelColor
        responseStatusLabel.setContentHuggingPriority(.required, for: .horizontal)

        responseMetaLabel.font = Theme.caption()
        responseMetaLabel.textColor = .secondaryLabelColor
        responseMetaLabel.lineBreakMode = .byTruncatingTail
        responseMetaLabel.maximumNumberOfLines = 1
        responseMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        copyResponseButton.target = self
        copyResponseButton.action = #selector(copyResponseClicked)
        copyResponseButton.isEnabled = false
        makeSmall(copyResponseButton)
        viewModeControl.segmentStyle = .rounded
        viewModeControl.selectedSegment = 0
        viewModeControl.target = self
        viewModeControl.action = #selector(responseViewModeChanged)
        viewModeControl.isEnabled = false
        expandAllButton.target = self
        expandAllButton.action = #selector(expandAllClicked)
        makeSmall(expandAllButton)
        expandAllButton.isEnabled = false
        collapseAllButton.target = self
        collapseAllButton.action = #selector(collapseAllClicked)
        makeSmall(collapseAllButton)
        collapseAllButton.isEnabled = false

        responseTabStrip.onSelect = { [weak self] index in
            self?.responseTab = index
            self?.applyResponseVisibility()
        }
        responseTabStrip.update(counts: [0, 0])

        let headerBar = NSView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        let hairline = NSBox()
        hairline.boxType = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false
        let controls = NSStackView(views: [responseStatusLabel, responseMetaLabel, spacerView(),
                                           viewModeControl, expandAllButton, collapseAllButton,
                                           copyResponseButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8
        controls.translatesAutoresizingMaskIntoConstraints = false
        for view in [responseTabStrip, controls, hairline] {
            headerBar.addSubview(view)
        }
        NSLayoutConstraint.activate([
            responseTabStrip.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            responseTabStrip.topAnchor.constraint(equalTo: headerBar.topAnchor),
            responseTabStrip.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            responseTabStrip.widthAnchor.constraint(greaterThanOrEqualToConstant: 132),
            controls.leadingAnchor.constraint(greaterThanOrEqualTo: responseTabStrip.trailingAnchor,
                                              constant: 12),
            controls.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            controls.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            hairline.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 34),
        ])

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("apiJSON"))
        responseOutline.addTableColumn(column)
        responseOutline.outlineTableColumn = column
        responseOutline.headerView = nil
        responseOutline.backgroundColor = .clear
        responseOutline.rowHeight = 24
        responseOutline.intercellSpacing = NSSize(width: 0, height: 0)
        responseOutline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        responseOutline.selectionHighlightStyle = .regular
        responseOutline.dataSource = self
        responseOutline.delegate = self
        installResponseContextMenu()
        let treeScroll = makeRoundedScroll(for: responseOutline)

        responseTextView.font = Theme.mono()
        responseTextView.isEditable = false
        responseTextView.isSelectable = true
        responseTextView.isRichText = false
        responseTextView.backgroundColor = .textBackgroundColor
        responseTextView.textContainerInset = NSSize(width: 6, height: 6)
        prepareEditor(responseTextView)
        let textScroll = makeRoundedScroll(for: responseTextView)

        responseEmptyLabel.font = Theme.body()
        responseEmptyLabel.textColor = .secondaryLabelColor
        responseEmptyLabel.alignment = .center
        responseEmptyLabel.maximumNumberOfLines = 6

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .small
        loadingSpinner.isDisplayedWhenStopped = false

        responseEmptyStack.orientation = .vertical
        responseEmptyStack.alignment = .centerX
        responseEmptyStack.spacing = 8
        responseEmptyStack.translatesAutoresizingMaskIntoConstraints = false
        responseEmptyStack.addArrangedSubview(loadingSpinner)
        responseEmptyStack.addArrangedSubview(responseEmptyLabel)

        let bodyHost = NSView()
        bodyHost.translatesAutoresizingMaskIntoConstraints = false
        for view in [treeScroll, textScroll, responseEmptyStack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            bodyHost.addSubview(view)
        }
        NSLayoutConstraint.activate([
            treeScroll.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            treeScroll.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            treeScroll.topAnchor.constraint(equalTo: bodyHost.topAnchor, constant: 6),
            treeScroll.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor),
            textScroll.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            textScroll.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            textScroll.topAnchor.constraint(equalTo: bodyHost.topAnchor, constant: 6),
            textScroll.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor),
            responseEmptyStack.centerXAnchor.constraint(equalTo: bodyHost.centerXAnchor),
            responseEmptyStack.centerYAnchor.constraint(equalTo: bodyHost.centerYAnchor),
            responseEmptyStack.widthAnchor.constraint(lessThanOrEqualTo: bodyHost.widthAnchor,
                                                      constant: -40),
        ])

        for view in [headerBar, bodyHost] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: pane.topAnchor),
            bodyHost.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            bodyHost.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            bodyHost.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            bodyHost.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        return APIPaneViewController(view: pane)
    }

    // MARK: - Small view helpers

    private func makeRoundedScroll(for document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        configureRoundedScroll(scroll, document: document)
        return scroll
    }

    private func configureRoundedScroll(_ scroll: NSScrollView, document: NSView) {
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        // The editor needs its own surface: with `drawsBackground = false` the
        // text floated over the pane and read as loose labels, not a code box.
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        scroll.layer?.cornerRadius = 6
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
    }

    /// Text views placed in a scroll view need the resizable-container setup or
    /// they keep a zero-height container and never lay out (no caret, no wrap).
    private func prepareEditor(_ textView: NSTextView) {
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 320,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
    }

    @discardableResult
    private func makeSmall(_ button: NSButton) -> NSButton {
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12)
        return button
    }

    private func spacerView() -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return spacer
    }

    private func inlineHint(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.caption()
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    // MARK: - Open tabs

    private func activeTab() -> APIOpenTab? {
        tabs.first { $0.id == activeTabID }
    }

    private func restoreTabs() {
        let restored = loadTabs()
        if restored.isEmpty {
            let spec = store.loadLastRequest() ?? APIRequestSpec()
            let tab = APIOpenTab(spec: spec)
            tab.name = spec.url.isEmpty ? "新建请求" : spec.suggestedName
            tabs = [tab]
        } else {
            tabs = restored
        }
        activate(tab: tabs[0])
    }

    @discardableResult
    private func newTab(selecting: Bool = true, spec: APIRequestSpec? = nil,
                        name: String? = nil, savedRequestID: UUID? = nil) -> APIOpenTab {
        commitActiveTab()
        let tab = APIOpenTab(spec: spec ?? APIRequestSpec())
        tab.savedRequestID = savedRequestID
        tab.name = name ?? (spec?.suggestedName ?? "新建请求")
        tabs.append(tab)
        persistTabs()
        if selecting {
            activate(tab: tab)
        } else {
            reloadTabs()
        }
        return tab
    }

    /// Opens (or focuses) a tab for a saved collection request.
    private func openRequest(_ request: APISavedRequest) {
        if let existing = tabs.first(where: { $0.savedRequestID == request.id }) {
            activate(tab: existing)
            return
        }
        commitActiveTab()
        let tab = APIOpenTab(spec: request.spec)
        tab.savedRequestID = request.id
        tab.name = request.name
        tabs.append(tab)
        persistTabs()
        activate(tab: tab)
    }

    private func activate(tab: APIOpenTab) {
        activeTabID = tab.id
        apply(spec: tab.spec)
        editingRequestName = tab.name
        section = Section(rawValue: tab.section) ?? .params
        sectionTab.select(index: section.rawValue, notify: false)
        applySectionVisibility()
        responseTab = tab.responseTab
        responseViewMode = tab.responseViewMode
        responseTabStrip.select(index: tab.responseTab, notify: false)
        renderResponse(for: tab)
        // The send button describes the VISIBLE tab, so it must be re-derived on
        // every switch: `renderResponse` restores labels and the spinner for a
        // tab with nothing in flight, and the loading state is re-applied only
        // when the switch lands on the tab that is actually still sending.
        updateSendButton(title: "发送", symbol: "paperplane.fill")
        if isSending, sendingTabID == tab.id { beginLoadingUI() }
        setRequestStatus("")
        reloadTabs()
    }

    private func switchTab(to id: UUID) {
        guard id != activeTabID, let tab = tabs.first(where: { $0.id == id }) else { return }
        activate(tab: tab)
    }

    private func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        if tab.savedRequestID == nil, tab.spec.url.trimmingCharacters(in: .whitespaces).isEmpty {
            // Nothing in it — close silently.
        } else if isTabDirty(tab) {
            commitActiveTab()
            guard confirmDestructive(title: "关闭「\(tab.name)」？",
                                     message: "该请求有未保存的修改，关闭后修改会丢失。",
                                     buttonTitle: "仍要关闭") else { return }
        }
        if tabs[index].id == sendingTabID {
            cancelRequestIfNeeded()
        }
        tabs.remove(at: index)
        persistTabs()
        purgeImportedProfiles()
        if tabs.isEmpty {
            newTab()
            return
        }
        if activeTabID == id {
            activate(tab: tabs[min(index, tabs.count - 1)])
        } else {
            reloadTabs()
        }
    }

    private func reloadTabs() {
        let infos = tabs.map { tab -> APIRequestTabInfo in
            APIRequestTabInfo(id: tab.id,
                              method: tab.id == activeTabID ? currentMethod() : tab.spec.method,
                              title: tab.id == activeTabID ? (editingRequestName ?? tab.name) : tab.name,
                              isDirty: isTabDirty(tab))
        }
        let signature = infos.map { "\($0.id.uuidString)|\($0.method.rawValue)|\($0.title)|\($0.isDirty)" }
            .joined(separator: "#") + "|\(activeTabID?.uuidString ?? "-")"
        guard signature != lastTabSignature else { return }
        lastTabSignature = signature
        tabBar.reload(tabs: infos, selectedID: activeTabID)
    }

    private func isTabDirty(_ tab: APIOpenTab) -> Bool {
        let spec = tab.id == activeTabID ? currentSpec() : tab.spec
        let name = tab.id == activeTabID ? (editingRequestName ?? tab.name) : tab.name
        guard let id = tab.savedRequestID,
              let saved = APICollectionStore.findRequest(collections, id: id) else {
            // An unsaved draft counts as dirty as soon as there is something to keep.
            return !spec.url.trimmingCharacters(in: .whitespaces).isEmpty
                || (!name.isEmpty && name != "新建请求")
        }
        return saved.name != name || saved.spec != spec
    }

    /// Writes the editor state back into the active tab so switching tabs,
    /// saving and sending all read one consistent snapshot.
    private func commitActiveTab() {
        guard let tab = activeTab() else { return }
        tab.spec = currentSpec()
        tab.name = editingRequestName ?? tab.name
        tab.section = section.rawValue
        tab.responseTab = responseTab
        tab.responseViewMode = responseViewMode
        reloadTabs()
    }

    private func showTabMenu(for id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        // Every row acts on the tab under the cursor, so make it active first —
        // a right-click that silently targets another tab reads as a bug.
        if id != activeTabID { activate(tab: tabs[index]) }
        let menu = NSMenu()
        menu.addItem(withTitle: "重命名…", action: #selector(renameActiveTabFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "另存为…", action: #selector(saveRequestAsClicked(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "复制为新请求", action: #selector(duplicateTab(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭", action: #selector(closeTabFromMenu(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "关闭其他", action: #selector(closeOtherTabs(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "关闭全部", action: #selector(closeAllTabs(_:)), keyEquivalent: "")
        for item in menu.items {
            item.target = self
            item.tag = index
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: tabBar.bounds.height),
                   in: tabBar)
    }

    private func showTabNewMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "新建请求", action: #selector(newTabFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "识别 cURL 新建", action: #selector(openCurlSheetAsNewTab), keyEquivalent: "")
        menu.addItem(withTitle: "新建集合…", action: #selector(newCollectionClicked), keyEquivalent: "")
        menu.addItem(withTitle: "导入集合 JSON…", action: #selector(importClicked), keyEquivalent: "")
        for item in menu.items { item.target = self }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: tabBar.bounds.height),
                   in: tabBar)
    }

    @objc private func newTabFromMenu() { newTab() }
    @objc private func openCurlSheetAsNewTab() { newTab(); openCurlSheet() }

    @objc private func renameActiveTabFromMenu(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag) else { return }
        if tabs[sender.tag].id != activeTabID { activate(tab: tabs[sender.tag]) }
        guard let name = promptForName(title: "重命名请求",
                                       initial: editingRequestName ?? "新建请求") else { return }
        editingRequestName = name
        activeTab()?.name = name
        persistTabs()
        reloadTabs()
    }

    @objc private func duplicateTab(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag) else { return }
        if tabs[sender.tag].id != activeTabID { activate(tab: tabs[sender.tag]) }
        commitActiveTab()
        guard let source = activeTab() else { return }
        let copy = APIOpenTab(spec: source.spec)
        copy.name = "\(source.name) 副本"
        tabs.append(copy)
        persistTabs()
        activate(tab: copy)
    }

    @objc private func closeTabFromMenu(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag) else { return }
        closeTab(id: tabs[sender.tag].id)
    }

    @objc private func closeOtherTabs(_ sender: NSMenuItem) {
        guard tabs.indices.contains(sender.tag) else { return }
        let keep = tabs[sender.tag].id
        for tab in tabs where tab.id != keep { closeTab(id: tab.id) }
        if let kept = tabs.first(where: { $0.id == keep }) { activate(tab: kept) }
    }

    @objc private func closeAllTabs(_ sender: NSMenuItem) {
        for tab in tabs.reversed() { closeTab(id: tab.id) }
    }

    // MARK: - Tab persistence

    private func persistTabs() {
        let states = tabs.map { APIPersistedTabState(savedRequestID: $0.savedRequestID,
                                                     name: $0.name,
                                                     spec: $0.spec) }
        guard let data = try? JSONEncoder().encode(states) else { return }
        UserDefaults.standard.set(data, forKey: Self.tabsKey)
    }

    private func loadTabs() -> [APIOpenTab] {
        guard let data = UserDefaults.standard.data(forKey: Self.tabsKey),
              let states = try? JSONDecoder().decode([APIPersistedTabState].self, from: data) else {
            return []
        }
        return states.compactMap { state in
            // A tab bound to a request that no longer exists is dropped: the
            // sidebar row is gone, so reopening it would create a duplicate.
            if let id = state.savedRequestID,
               APICollectionStore.findRequest(collections, id: id) == nil { return nil }
            let tab = APIOpenTab(spec: state.spec)
            tab.savedRequestID = state.savedRequestID
            // An UNBOUND tab took its name from the old default that included the
            // method; the badge already shows it, so the prefix goes. A tab bound
            // to a saved request keeps its record name so title and sidebar agree.
            var restoredName = state.savedRequestID == nil
                ? APIRequestSpec.strippingMethodPrefix(state.name)
                : state.name
            // The pre-1.42.2 default for an EMPTY url was 「GET 请求」; stripped it reads
            // 「请求」, which is not the current default 「新建请求」, so a brand-new restored
            // tab would wear the unsaved-dot and 关闭 would ask whether to keep nothing.
            if state.savedRequestID == nil, restoredName == "请求" { restoredName = "新建请求" }
            tab.name = restoredName
            return tab
        }
    }

    // MARK: - Request builder

    private func currentMethod() -> HTTPMethod {
        let index = methodPopup.indexOfSelectedItem
        return (index >= 0 && index < HTTPMethod.allCases.count) ? HTTPMethod.allCases[index] : .get
    }

    private var currentPill: APIBodyPill {
        APIBodyPill.from(mode: bodyMode, format: rawFormat)
    }

    private func currentSpec() -> APIRequestSpec {
        APIRequestSpec(method: currentMethod(),
                       url: urlField.stringValue,
                       headers: headers,
                       bodyMode: bodyMode,
                       rawBody: bodyTextView.string,
                       rawFormat: rawFormat,
                       formData: formDataFields,
                       urlEncoded: urlEncodedFields,
                       binaryFilePath: binaryFilePath,
                       authProfileID: authProfileID)
    }

    private var editingRequestName: String?

    private func apply(spec: APIRequestSpec) {
        methodPopup.selectItem(withTitle: spec.method.rawValue)
        urlField.stringValue = Self.oneLine(spec.url)
        syncParamsFromURL()
        headers = spec.headers
        rebuildHeaderRows()
        bodyMode = spec.bodyMode
        rawFormat = spec.rawFormat
        formDataFields = spec.formData
        urlEncodedFields = spec.urlEncoded
        binaryFilePath = spec.binaryFilePath
        authProfileID = spec.authProfileID
        bodyTextView.string = spec.rawBody
        pillRow.select(currentPill)
        updateBodyModeUI()
        rebuildAuthSection()
        updateSectionCounts()
    }

    @objc private func methodChanged() {
        activeTab()?.spec = currentSpec()
        reloadTabs()
    }

    private func applySectionVisibility() {
        paramsContainer.isHidden = section != .params
        bodyContainer.isHidden = section != .body
        headersContainer.isHidden = section != .headers
        authContainer.isHidden = section != .auth
    }

    private func updateSectionCounts() {
        let bodyCount: Int
        switch currentPill {
        case .none: bodyCount = 0
        case .formData: bodyCount = formDataFields.filter { !$0.key.isEmpty }.count
        case .urlEncoded: bodyCount = urlEncodedFields.filter { !$0.key.isEmpty }.count
        case .binary: bodyCount = (binaryFilePath?.isEmpty == false) ? 1 : 0
        case .json, .xml, .text, .html, .javascript:
            bodyCount = bodyTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 1
        }
        sectionTab.update(counts: [
            APIQueryParams.count(in: urlField.stringValue),
            bodyCount,
            headers.filter { !$0.key.isEmpty }.count,
            authProfileID == nil ? 0 : 1,
        ])
    }

    /// The response tab bar carries the header count only — 「Body」 with a
    /// number would suggest a count nobody can verify.
    private func updateResponseTabCount(headers: Int) {
        responseTabStrip.update(counts: [0, headers])
    }

    // MARK: - Params ↔ URL sync

    private func syncParamsFromURL() {
        paramFields = APIQueryParams.parse(from: urlField.stringValue)
        rebuildParamRows()
    }

    /// Empty-state line for a key-value stack.
    ///
    /// The stacks align arranged views by `.width`, which does not stretch a
    /// label that already has an intrinsic width — without the leading pin the
    /// line lands against the trailing edge of the pane.
    private func addEmptyHint(_ stack: NSStackView, _ text: String) {
        let field = Theme.hint(text)
        field.alignment = .left
        stack.addArrangedSubview(field)
        field.leadingAnchor.constraint(equalTo: stack.leadingAnchor).isActive = true
    }

    private func rebuildParamRows() {
        for view in paramsStack.arrangedSubviews {
            paramsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if paramFields.isEmpty {
            addEmptyHint(paramsStack, "暂无参数，点击「添加参数」，或直接在 URL 中输入 ?a=1")
            return
        }
        for field in paramFields {
            let row = APIKeyValueRowView(enabled: field.enabled,
                                         key: field.key,
                                         value: field.value,
                                         keyPlaceholder: "参数名",
                                         valuePlaceholder: "参数值",
                                         toggleToolTip: "启用 / 停用此参数",
                                         removeToolTip: "删除此参数")
            row.onToggle = { [weak self] enabled in
                self?.updateParam(id: field.id) { $0.enabled = enabled }
            }
            row.onKeyChange = { [weak self] text in
                self?.updateParam(id: field.id) { $0.key = text }
            }
            row.onValueChange = { [weak self] text in
                self?.updateParam(id: field.id) { $0.value = text }
            }
            row.onRemove = { [weak self] in self?.removeParam(id: field.id) }
            paramsStack.addArrangedSubview(row)
        }
    }

    private func updateParam(id: UUID, _ mutate: (inout APIBodyField) -> Void) {
        guard let index = paramFields.firstIndex(where: { $0.id == id }) else { return }
        mutate(&paramFields[index])
        pushParamsToURL()
    }

    private func removeParam(id: UUID) {
        paramFields.removeAll { $0.id == id }
        pushParamsToURL()
        rebuildParamRows()
    }

    @objc private func addParamClicked() {
        paramFields.append(APIBodyField())
        pushParamsToURL()
        rebuildParamRows()
    }

    /// Rows are the editor of record: every change rewrites the query part of
    /// the URL. Programmatic writes never fire `controlTextDidChange`, so the
    /// reverse direction (URL → rows) cannot loop.
    private func pushParamsToURL() {
        urlField.stringValue = APIQueryParams.apply(paramFields, to: urlField.stringValue)
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    // MARK: - Headers

    private func rebuildHeaderRows() {
        for view in headersStack.arrangedSubviews {
            headersStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        if headers.isEmpty {
            addEmptyHint(headersStack, "暂无请求头，点击「添加请求头」")
            return
        }
        for header in headers {
            let row = APIKeyValueRowView(enabled: header.enabled,
                                         key: header.key,
                                         value: header.value,
                                         keyPlaceholder: "Header",
                                         valuePlaceholder: "值",
                                         toggleToolTip: "启用 / 停用此请求头",
                                         removeToolTip: "删除此请求头")
            row.onToggle = { [weak self] enabled in
                self?.updateHeader(id: header.id) { $0.enabled = enabled }
            }
            row.onKeyChange = { [weak self] text in
                self?.updateHeader(id: header.id) { $0.key = text }
            }
            row.onValueChange = { [weak self] text in
                self?.updateHeader(id: header.id) { $0.value = text }
            }
            row.onRemove = { [weak self] in self?.removeHeader(id: header.id) }
            headersStack.addArrangedSubview(row)
        }
    }

    private func updateHeader(id: UUID, _ mutate: (inout APIHeader) -> Void) {
        guard let index = headers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&headers[index])
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    private func removeHeader(id: UUID) {
        headers.removeAll { $0.id == id }
        rebuildHeaderRows()
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    @objc private func addHeaderClicked() {
        headers.append(APIHeader())
        rebuildHeaderRows()
        updateSectionCounts()
    }

    // MARK: - Request body

    private func bodyPillChosen(_ pill: APIBodyPill) {
        guard let tab = activeTab() else { return }
        commitActiveTab()
        tab.spec.bodyMode = pill.bodyMode
        tab.spec.rawFormat = pill.rawFormat
        apply(spec: tab.spec)
        reloadTabs()
    }

    private func updateBodyModeUI() {
        let pairMode = bodyMode == .formData || bodyMode == .urlEncoded
        pillRow.select(currentPill)
        bodyKeyValueScroll.isHidden = !pairMode
        bodyRawScroll.isHidden = bodyMode != .raw
        binaryRow.isHidden = bodyMode != .binary
        formatButton.isHidden = currentPill != .json
        minifyButton.isHidden = currentPill != .json
        addBodyFieldButton.isHidden = !pairMode
        if pairMode { rebuildBodyFieldRows() }
        updateBodyHint()
        updateBinaryUI()
    }

    private func updateBodyHint() {
        bodyHintLabel.stringValue = "未填 Content-Type 时自动使用 \(currentPill.contentTypeHint)"
        bodyHintLabel.toolTip = bodyHintLabel.stringValue
    }

    private func rebuildBodyFieldRows() {
        for view in bodyKeyValueStack.arrangedSubviews {
            bodyKeyValueStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let fields = bodyMode == .formData ? formDataFields : urlEncodedFields
        if fields.isEmpty {
            addEmptyHint(bodyKeyValueStack, bodyMode == .formData
                ? "暂无表单字段，点击「添加字段」"
                : "暂无编码字段，点击「添加字段」")
            return
        }
        for field in fields {
            let row = APIKeyValueRowView(enabled: field.enabled,
                                         key: field.key,
                                         value: field.value,
                                         keyPlaceholder: bodyMode == .formData ? "字段名" : "键",
                                         valuePlaceholder: "值",
                                         toggleToolTip: "启用 / 停用此字段",
                                         removeToolTip: "删除此字段")
            row.onToggle = { [weak self] enabled in
                self?.updateBodyField(id: field.id) { $0.enabled = enabled }
            }
            row.onKeyChange = { [weak self] text in
                self?.updateBodyField(id: field.id) { $0.key = text }
            }
            row.onValueChange = { [weak self] text in
                self?.updateBodyField(id: field.id) { $0.value = text }
            }
            row.onRemove = { [weak self] in self?.removeBodyField(id: field.id) }
            bodyKeyValueStack.addArrangedSubview(row)
        }
    }

    private func updateBodyField(id: UUID, _ mutate: (inout APIBodyField) -> Void) {
        switch bodyMode {
        case .formData:
            guard let index = formDataFields.firstIndex(where: { $0.id == id }) else { return }
            mutate(&formDataFields[index])
        case .urlEncoded:
            guard let index = urlEncodedFields.firstIndex(where: { $0.id == id }) else { return }
            mutate(&urlEncodedFields[index])
        default:
            break
        }
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    private func removeBodyField(id: UUID) {
        switch bodyMode {
        case .formData:
            formDataFields.removeAll { $0.id == id }
        case .urlEncoded:
            urlEncodedFields.removeAll { $0.id == id }
        default:
            return
        }
        rebuildBodyFieldRows()
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    @objc private func addBodyFieldClicked() {
        switch bodyMode {
        case .formData:
            formDataFields.append(APIBodyField())
        case .urlEncoded:
            urlEncodedFields.append(APIBodyField())
        default:
            return
        }
        rebuildBodyFieldRows()
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
    }

    @objc private func formatBodyClicked() {
        guard let pretty = APIJSONFormatting.pretty(bodyTextView.string) else {
            setRequestStatus("请求体不是合法 JSON，无法格式化", color: .systemRed)
            return
        }
        bodyTextView.string = pretty
        activeTab()?.spec = currentSpec()
        setRequestStatus("已格式化")
        updateSectionCounts()
    }

    @objc private func minifyBodyClicked() {
        guard let minified = APIJSONFormatting.minified(bodyTextView.string) else {
            setRequestStatus("请求体不是合法 JSON，无法压缩", color: .systemRed)
            return
        }
        bodyTextView.string = minified
        activeTab()?.spec = currentSpec()
        setRequestStatus("已压缩")
        updateSectionCounts()
    }

    private func updateBinaryUI() {
        let path = binaryFilePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if path.isEmpty {
            binaryPathLabel.stringValue = "未选择文件"
            binaryPathLabel.textColor = .secondaryLabelColor
            binaryPathLabel.toolTip = nil
        } else {
            binaryPathLabel.stringValue = path
            binaryPathLabel.textColor = .labelColor
            binaryPathLabel.toolTip = path
        }
    }

    @objc private func chooseBinaryFileClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择要发送的文件"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.item]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if let path = binaryFilePath, FileManager.default.fileExists(atPath: path) {
            panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        binaryFilePath = url.path
        commitActiveTab()
        updateBodyUIOnly()
        updateSectionCounts()
    }

    /// Binary picks change only the file label — re-apply without rebuilding rows.
    private func updateBodyUIOnly() {
        updateBinaryUI()
        updateBodyHint()
    }

    private func setRequestStatus(_ text: String, color: NSColor = .secondaryLabelColor) {
        requestStatusLabel.stringValue = text
        requestStatusLabel.textColor = color
        requestStatusLabel.isHidden = text.isEmpty
        requestStatusLabel.toolTip = text.isEmpty ? nil : text
    }

    // MARK: - Sidebar

    private func rebuildSidebar() {
        treeNodes = APISidebarTree.build(collections: collections, query: searchField.stringValue)
        sidebarOutline.reloadData()
        sidebarSelectedRow = -1
        let filtering = !searchField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        for node in treeNodes {
            sidebarOutline.expandItem(node)
            // While filtering, also open folders — a match buried three levels
            // down would otherwise be invisible behind a collapsed branch.
            if filtering {
                for child in node.children where !child.children.isEmpty {
                    sidebarOutline.expandItem(child)
                }
            }
        }
        let empty = treeNodes.isEmpty
        sidebarOutline.enclosingScrollView?.isHidden = empty
        sidebarEmptyLabel.isHidden = !empty
        sidebarEmptyLabel.stringValue = collections.isEmpty
            ? "还没有接口\n点「＋」新建请求，或导入 Postman 集合 JSON"
            : "没有匹配的接口"
        // Keep the row for the request that is open highlighted.
        if let id = activeTab()?.savedRequestID { selectSidebarRequest(id: id) }
    }

    private func selectSidebarRequest(id: UUID) {
        guard let node = findRequestNode(id: id) else { return }
        let row = sidebarOutline.row(forItem: node)
        guard row >= 0 else { return }
        sidebarOutline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        sidebarOutline.scrollRowToVisible(row)
    }

    private func findRequestNode(id: UUID) -> APITreeNode? {
        func search(_ nodes: [APITreeNode]) -> APITreeNode? {
            for node in nodes {
                if case .request(let request) = node.kind, request.id == id { return node }
                if let hit = search(node.children) { return hit }
            }
            return nil
        }
        return search(treeNodes)
    }

    private func targetCollectionID() -> UUID? {
        if let node = selectedSidebarContainerNode() { return node.collectionID }
        if let mine = collections.first(where: { $0.name == APICollectionStore.myCollectionName }) {
            return mine.id
        }
        return collections.first?.id
    }

    /// The container a new/renamed item should land in, taken from the selected
    /// sidebar row: a collection → itself, a folder → that folder, a request →
    /// the folder (or collection) holding it.
    private func selectedSidebarContainerNode() -> (collectionID: UUID, folderID: UUID?)? {
        let row = sidebarOutline.selectedRow
        guard row >= 0, let node = sidebarOutline.item(atRow: row) as? APITreeNode else { return nil }
        switch node.kind {
        case .collection(let id, _, _):
            return (id, nil)
        case .folder(let id, _, _):
            return (node.collectionID, id)
        case .request:
            return (node.collectionID, node.folderID)
        }
    }

    @objc private func sidebarAddClicked(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "新建请求", action: #selector(newTabFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "在当前目录新建请求…", action: #selector(newSavedRequestClicked), keyEquivalent: "")
        menu.addItem(withTitle: "新建文件夹", action: #selector(newFolderClicked), keyEquivalent: "")
        menu.addItem(withTitle: "新建集合", action: #selector(newCollectionClicked), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "导入 Postman 集合…", action: #selector(importClicked), keyEquivalent: "")
        menu.addItem(withTitle: "识别 cURL 新建", action: #selector(openCurlSheetAsNewTab), keyEquivalent: "")
        for item in menu.items { item.target = self }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.height + 4),
                   in: sender.superview)
    }

    @objc private func newCollectionClicked() {
        guard let name = promptForName(title: "新建集合", initial: "") else { return }
        collections.append(APICollection(name: name))
        persistCollections()
        rebuildSidebar()
        CaptureToast.shared.show("已新建集合「\(name)」", symbol: "checkmark.circle")
    }

    @objc private func newFolderClicked() {
        guard let location = selectedSidebarContainerNode() ?? fallbackLocation() else {
            CaptureToast.shared.show("请先选择要存放文件夹的集合", symbol: "exclamationmark.triangle")
            return
        }
        createFolder(collectionID: location.collectionID, folderID: location.folderID)
    }

    /// A right-click does not move the outline selection, so the tree menus carry
    /// their own target instead of reading the selected row.
    @objc private func menuNewFolderIn(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget else { return }
        createFolder(collectionID: target.collectionID, folderID: target.folderID)
    }

    private func createFolder(collectionID: UUID, folderID: UUID?) {
        guard let name = promptForName(title: "新建文件夹", initial: "") else { return }
        collections = APICollectionStore.addingFolder(collections, name: name,
                                                      collectionID: collectionID,
                                                      parentFolderID: folderID)
        persistCollections()
        rebuildSidebar()
        CaptureToast.shared.show("已新建文件夹「\(name)」", symbol: "checkmark.circle")
    }

    @objc private func newSavedRequestClicked() {
        guard let location = selectedSidebarContainerNode() ?? fallbackLocation() else {
            CaptureToast.shared.show("请先新建集合", symbol: "exclamationmark.triangle")
            return
        }
        guard let name = promptForName(title: "新建请求", initial: "新建请求") else { return }
        let request = APISavedRequest(name: name, spec: APIRequestSpec())
        collections = APICollectionStore.insertingRequest(collections, request,
                                                          collectionID: location.collectionID,
                                                          folderID: location.folderID)
        persistCollections()
        rebuildSidebar()
        openRequest(request)
        selectSidebarRequest(id: request.id)
    }

    private func fallbackLocation() -> (collectionID: UUID, folderID: UUID?)? {
        if let mine = collections.first(where: { $0.name == APICollectionStore.myCollectionName }) {
            return (mine.id, nil)
        }
        if let first = collections.first { return (first.id, nil) }
        return nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // The response menu is built once; only its enablement follows the row
        // under the cursor. Without this branch the sidebar rebuild below would
        // empty it.
        if menu === responseContextMenu {
            updateResponseContextMenu(menu)
            return
        }
        menu.removeAllItems()
        let row = sidebarOutline.clickedRow
        guard row >= 0, let node = sidebarOutline.item(atRow: row) as? APITreeNode else { return }
        let target = APISidebarTarget(node: node)
        switch node.kind {
        case .request:
            add(menu, "打开", #selector(menuOpenRequest(_:)), target, tag: 0)
            add(menu, "重命名…", #selector(menuRenameRequest(_:)), target, tag: 1)
            add(menu, "复制到新标签", #selector(menuOpenRequest(_:)), target, tag: 2)
            menu.addItem(.separator())
            add(menu, "删除请求", #selector(menuDeleteRequest(_:)), target, tag: 3)
        case .folder:
            add(menu, "新建请求…", #selector(menuNewRequestIn(_:)), target, tag: 0)
            add(menu, "新建文件夹", #selector(menuNewFolderIn(_:)), target, tag: 0)
            menu.addItem(.separator())
            add(menu, "重命名…", #selector(menuRenameFolder(_:)), target, tag: 1)
            add(menu, "删除文件夹", #selector(menuDeleteFolder(_:)), target, tag: 2)
        case .collection:
            add(menu, "新建请求…", #selector(menuNewRequestIn(_:)), target, tag: 0)
            add(menu, "新建文件夹", #selector(menuNewFolderIn(_:)), target, tag: 0)
            menu.addItem(.separator())
            add(menu, "重命名集合…", #selector(menuRenameCollection(_:)), target, tag: 1)
            add(menu, "删除集合", #selector(menuDeleteCollection(_:)), target, tag: 2)
        }
    }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector,
                     _ target: APISidebarTarget, tag: Int) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = target
        item.tag = tag
        menu.addItem(item)
    }

    @objc private func menuOpenRequest(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget,
              let id = target.requestID,
              let request = APICollectionStore.findRequest(collections, id: id) else { return }
        if sender.tag == 2 {
            let copy = APISavedRequest(name: "\(request.name) 副本", spec: request.spec)
            newTab(spec: copy.spec, name: copy.name)
        } else {
            openRequest(request)
        }
    }

    @objc private func menuRenameRequest(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget,
              let id = target.requestID,
              let request = APICollectionStore.findRequest(collections, id: id) else { return }
        guard let name = promptForName(title: "重命名请求", initial: request.name) else { return }
        var updated = request
        updated.name = name
        collections = APICollectionStore.updatingRequest(collections, updated)
        persistCollections()
        rebuildSidebar()
        if let tab = tabs.first(where: { $0.savedRequestID == id }) {
            tab.name = name
            if tab.id == activeTabID { editingRequestName = name }
            persistTabs()
            reloadTabs()
        }
    }

    @objc private func menuDeleteRequest(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget,
              let id = target.requestID,
              let request = APICollectionStore.findRequest(collections, id: id) else { return }
        guard confirmDestructive(title: "删除请求「\(request.name)」？",
                                 message: "删除后无法恢复。",
                                 buttonTitle: "删除") else { return }
        collections = APICollectionStore.removingRequest(collections, id: id)
        persistCollections()
        rebuildSidebar()
        for tab in tabs where tab.savedRequestID == id {
            tab.savedRequestID = nil
            tab.name = request.name
        }
        persistTabs()
        reloadTabs()
        purgeImportedProfiles()
        CaptureToast.shared.show("已删除请求", symbol: "trash")
    }

    @objc private func menuNewRequestIn(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget else { return }
        guard let name = promptForName(title: "新建请求", initial: "新建请求") else { return }
        let request = APISavedRequest(name: name, spec: APIRequestSpec())
        collections = APICollectionStore.insertingRequest(collections, request,
                                                          collectionID: target.collectionID,
                                                          folderID: target.folderID)
        persistCollections()
        rebuildSidebar()
        openRequest(request)
        selectSidebarRequest(id: request.id)
    }

    @objc private func menuRenameFolder(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget,
              let folderID = target.folderID,
              let folder = findFolder(id: folderID) else { return }
        guard let name = promptForName(title: "重命名文件夹", initial: folder.name) else { return }
        collections = APICollectionStore.renamingFolder(collections, id: folderID, name: name)
        persistCollections()
        rebuildSidebar()
    }

    @objc private func menuDeleteFolder(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget,
              let folderID = target.folderID,
              let folder = findFolder(id: folderID) else { return }
        guard confirmDestructive(title: "删除文件夹「\(folder.name)」？",
                                 message: "其中的 \(folder.requestCount) 个请求会一并移除，删除后无法恢复。",
                                 buttonTitle: "删除") else { return }
        collections = APICollectionStore.removingFolder(collections, id: folderID)
        persistCollections()
        rebuildSidebar()
        purgeImportedProfiles()
        CaptureToast.shared.show("已删除文件夹", symbol: "trash")
    }

    @objc private func menuRenameCollection(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget else { return }
        guard let collection = collections.first(where: { $0.id == target.collectionID }) else { return }
        guard let name = promptForName(title: "重命名集合", initial: collection.name) else { return }
        collections = APICollectionStore.renamingCollection(collections, id: target.collectionID, name: name)
        persistCollections()
        rebuildSidebar()
    }

    @objc private func menuDeleteCollection(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? APISidebarTarget else { return }
        guard let collection = collections.first(where: { $0.id == target.collectionID }) else { return }
        guard confirmDestructive(title: "删除集合「\(collection.name)」？",
                                 message: "集合中的 \(collection.requestCount) 个请求会一并移除，删除后无法恢复。",
                                 buttonTitle: "删除") else { return }
        collections = APICollectionStore.removingCollection(collections, id: target.collectionID)
        persistCollections()
        rebuildSidebar()
        for tab in tabs {
            // The request went with the collection: keep the tab as a draft.
            if let id = tab.savedRequestID,
               APICollectionStore.findRequest(collections, id: id) == nil {
                tab.savedRequestID = nil
            }
        }
        persistTabs()
        reloadTabs()
        purgeImportedProfiles()
        CaptureToast.shared.show("已删除集合", symbol: "trash")
    }

    private func findFolder(id: UUID) -> APIFolder? {
        for collection in collections {
            if let hit = searchFolder(id: id, in: collection.folders) { return hit }
        }
        return nil
    }

    private func searchFolder(id: UUID, in folders: [APIFolder]) -> APIFolder? {
        for folder in folders {
            if folder.id == id { return folder }
            if let hit = searchFolder(id: id, in: folder.folders) { return hit }
        }
        return nil
    }

    private func persistCollections() {
        store.saveCollections(collections)
    }

    /// Drops import-generated auth profiles once nothing references them — the
    /// collection or request is deleted, a re-import replaced the request, or the last
    /// draft tab holding one closed. Manual profiles are never touched and a profile
    /// still attached to a surviving request or an open tab survives, so deleting one
    /// collection cannot strip the credential another request points at. The Keychain
    /// secret goes with the metadata inside `APIAuthStore.delete`.
    private func purgeImportedProfiles() {
        var referenced = APIImportSecrets.referencedProfileIDs(in: collections)
        for tab in tabs {
            if let id = tab.spec.authProfileID { referenced.insert(id) }
        }
        let doomed = APIImportSecrets.collectDeletions(profiles: authStore.profiles,
                                                       referenced: referenced)
        guard !doomed.isEmpty else { return }
        for id in doomed {
            authStore.delete(id: id)
        }
        // The profile popup is the only place a profile is visible; a cleared
        // attachment inside it is what tells the user the credential is gone.
        rebuildAuthSection()
    }

    @objc private func importClicked() {
        let panel = NSOpenPanel()
        panel.title = "导入 API 集合"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }

        var imported: [APICollection] = []
        var warnings: [String] = []
        var errors: [String] = []
        for url in panel.urls {
            do {
                let data = try Data(contentsOf: url)
                let name = url.deletingPathExtension().lastPathComponent
                let result = try APICollectionStore.importCollections(from: data, fileName: name)
                imported.append(contentsOf: result.collections)
                warnings.append(contentsOf: result.warnings)
            } catch {
                errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        guard !imported.isEmpty else {
            showAlert("导入失败", errors.isEmpty ? "没有可导入的请求" : errors.joined(separator: "\n"))
            return
        }
        // Credentials arrive inline (Postman substitutes `{{token}}` before export),
        // so without this pass a live key would be stored in UserDefaults as part of
        // the request spec — and an unredacted code export could not hide it.
        let secrets = APIImportSecrets.extract(from: imported)
        for profile in secrets.profiles { authStore.save(profile) }
        imported = secrets.collections
        warnings.append(contentsOf: secrets.notes)
        collections = APICollectionStore.merge(imported, into: collections)
        persistCollections()
        rebuildSidebar()
        // A re-import rewrites the request specs with NEW profile ids, so the profiles
        // the previous import made for the same requests would otherwise pile up in the
        // list as unreachable duplicates.
        purgeImportedProfiles()
        let count = imported.reduce(0) { $0 + $1.requestCount }
        if errors.isEmpty && warnings.isEmpty {
            CaptureToast.shared.show("已导入 \(count) 个请求", symbol: "checkmark.circle")
        } else {
            showAlert("导入完成（\(count) 个请求）", (errors + warnings).joined(separator: "\n"))
        }
    }

    private func confirmDestructive(title: String, message: String, buttonTitle: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: buttonTitle)
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func promptForName(title: String, initial: String,
                               message: String? = nil) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        if let message { alert.informativeText = message }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = initial
        field.placeholderString = "名称"
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            setRequestStatus("名称不能为空", color: .systemRed)
            return nil
        }
        return name
    }

    // MARK: - Save

    @objc fileprivate func saveRequestClicked() {
        commitActiveTab()
        guard let tab = activeTab() else { return }
        let spec = tab.spec
        guard spec.resolvedURL() != nil else {
            setRequestStatus("请输入有效的 URL 后再保存", color: .systemRed)
            return
        }
        if let id = tab.savedRequestID,
           let existing = APICollectionStore.findRequest(collections, id: id) {
            let updated = APISavedRequest(id: id,
                                          name: editingRequestName ?? existing.name,
                                          spec: spec)
            collections = APICollectionStore.updatingRequest(collections, updated)
            tab.name = updated.name
            finishSave(tab: tab, request: updated, message: "已保存「\(updated.name)」")
            return
        }
        presentSaveAs(targetTab: tab)
    }

    @objc private func saveRequestAsClicked(_ sender: Any?) {
        commitActiveTab()
        guard let tab = activeTab() else { return }
        guard tab.spec.resolvedURL() != nil else {
            setRequestStatus("请输入有效的 URL 后再保存", color: .systemRed)
            return
        }
        presentSaveAs(targetTab: tab)
    }

    /// `base`, suffixed with ` 2` / ` 3` … when that title is already held by ANOTHER
    /// request in the given container. Titles no longer embed the method (the badge paints
    /// it), so two requests on one path collide on the same default name, and saving
    /// reuses a same-name record — without this the older request would be retired silently.
    private func uniqueSaveName(_ base: String, collectionID: UUID, folderID: UUID?,
                                except id: UUID?) -> String {
        let taken = Set(collectionRequests(collectionID: collectionID, folderID: folderID)
            .filter { $0.id != id }
            .map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var index = 2
        while taken.contains("\(base) \(index)".lowercased()) { index += 1 }
        return "\(base) \(index)"
    }

    private func presentSaveAs(targetTab tab: APIOpenTab) {
        guard !collections.isEmpty || ensureMyCollection() else { return }
        let alert = NSAlert()
        alert.messageText = "保存请求"
        alert.informativeText = "同名且同方法的请求会被覆盖；同名为其他方法的请求会另存新名称。"
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        nameField.placeholderString = "请求名称"
        let location = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        location.pullsDown = false
        populateSaveTargets(location, preferred: tab.savedRequestID)
        var defaultName = editingRequestName ?? tab.spec.suggestedName
        // A title no longer carries the method (the badge paints it), so a GET and a POST
        // of one path share the same default name — and the save below overwrites a
        // same-name record. Only a clash with a DIFFERENT method is dodged: re-saving over
        // the same-method record is the update the user asked for, and the dialog says so.
        if editingRequestName == nil,
           let target = location.selectedItem?.representedObject as? APISaveTarget,
           collectionRequests(collectionID: target.collectionID, folderID: target.folderID)
               .contains(where: {
                   $0.name == defaultName
                       && $0.id != tab.savedRequestID
                       && $0.spec.method != tab.spec.method
               }) {
            defaultName = uniqueSaveName(defaultName, collectionID: target.collectionID,
                                         folderID: target.folderID, except: tab.savedRequestID)
        }
        nameField.stringValue = defaultName
        // The accessory is placed by FRAME. An Auto-Layout `NSStackView` here
        // arrives with a zero frame, so NSAlert derives no geometry from it and
        // the field ends up painted over the message text (what the 保存 dialog
        // looked like). Container coordinates are bottom-up, so the name field
        // sits above the collection popup.
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 62))
        nameField.frame = NSRect(x: 0, y: 36, width: 340, height: 24)
        location.frame = NSRect(x: 0, y: 2, width: 340, height: 26)
        accessory.addSubview(nameField)
        accessory.addSubview(location)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedName = name
        guard !name.isEmpty else {
            setRequestStatus("请求名称不能为空", color: .systemRed)
            return
        }
        guard let target = location.selectedItem?.representedObject as? APISaveTarget else { return }
        // Same-name request in the chosen folder → overwrite it in place, which is what
        // the dialog announces. A record that shares only the NAME but uses a DIFFERENT
        // method is a different endpoint, so it is not silently retired — it gets its own
        // title. The prefill covers the folder open when the dialog appeared; this covers
        // a folder the user switches to or types over.
        let siblings = collectionRequests(collectionID: target.collectionID, folderID: target.folderID)
        let sameName = siblings.first { $0.name == name }
        var existing = sameName
        if let clash = sameName,
           clash.id != tab.savedRequestID,
           clash.spec.method != tab.spec.method {
            name = uniqueSaveName(name, collectionID: target.collectionID,
                                  folderID: target.folderID, except: nil)
            existing = nil
        }
        let saved = APISavedRequest(id: existing?.id ?? UUID(), name: name, spec: tab.spec)
        if existing != nil {
            collections = APICollectionStore.updatingRequest(collections, saved)
        } else {
            collections = APICollectionStore.insertingRequest(collections, saved,
                                                              collectionID: target.collectionID,
                                                              folderID: target.folderID)
        }
        tab.savedRequestID = saved.id
        tab.name = saved.name
        editingRequestName = saved.name
        // An auto-rename must be visible: otherwise the entry appears under a title the
        // user never typed and the overwrite they expected simply does not happen.
        let message = name == typedName
            ? "已保存到「\(target.title)」"
            : "已保存为「\(saved.name)」（同名请求已存在）"
        finishSave(tab: tab, request: saved, message: message)
    }

    private func finishSave(tab: APIOpenTab, request: APISavedRequest, message: String) {
        persistCollections()
        persistTabs()
        rebuildSidebar()
        selectSidebarRequest(id: request.id)
        setRequestStatus("")
        reloadTabs()
        // Saving after detaching/clearing an auth profile must retire imported profiles
        // that no surviving request/tab references.
        purgeImportedProfiles()
        CaptureToast.shared.show(message, symbol: "checkmark.circle")
    }

    /// Creates 「我的接口」 when the sidebar is completely empty so 保存 always
    /// has somewhere to go.
    private func ensureMyCollection() -> Bool {
        if collections.contains(where: { $0.name == APICollectionStore.myCollectionName }) { return true }
        if collections.isEmpty {
            collections.append(APICollection(name: APICollectionStore.myCollectionName))
        }
        persistCollections()
        rebuildSidebar()
        return !collections.isEmpty
    }

    private func collectionRequests(collectionID: UUID, folderID: UUID?) -> [APISavedRequest] {
        guard let collection = collections.first(where: { $0.id == collectionID }) else { return [] }
        guard let folderID else { return collection.requests }
        return searchFolder(id: folderID, in: collection.folders)?.requests ?? []
    }

    /// Flatten collections + folders into popup rows (indented by depth).
    private func populateSaveTargets(_ popup: NSPopUpButton, preferred: UUID?) {
        popup.removeAllItems()
        var best: APISaveTarget?
        func append(collection: APICollection) {
            let own = APISaveTarget(collectionID: collection.id, folderID: nil,
                                    title: collection.name)
            popup.addItem(withTitle: collection.name)
            popup.lastItem?.representedObject = own
            if preferred != nil, collection.requests.contains(where: { $0.id == preferred }) {
                best = own
            }
            func walk(_ folders: [APIFolder], depth: Int) {
                for folder in folders {
                    let indent = String(repeating: "  ", count: depth)
                    let target = APISaveTarget(collectionID: collection.id, folderID: folder.id,
                                               title: indent + folder.name)
                    popup.addItem(withTitle: indent + folder.name)
                    popup.lastItem?.representedObject = target
                    if let id = preferred,
                       folder.requests.contains(where: { $0.id == id }) { best = target }
                    walk(folder.folders, depth: depth + 1)
                }
            }
            walk(collection.folders, depth: 1)
        }
        for collection in collections { append(collection: collection) }
        if let best, let index = popup.itemTitles.firstIndex(of: best.title) {
            popup.selectItem(at: index)
        }
    }

    @objc private func deleteRequestClicked() {
        commitActiveTab()
        guard let tab = activeTab() else { return }
        guard let id = tab.savedRequestID,
              let request = APICollectionStore.findRequest(collections, id: id) else {
            CaptureToast.shared.show("当前请求尚未保存", symbol: "exclamationmark.triangle")
            return
        }
        guard confirmDestructive(title: "删除请求「\(request.name)」？",
                                 message: "删除后无法恢复；当前标签会保留为未保存草稿。",
                                 buttonTitle: "删除") else { return }
        collections = APICollectionStore.removingRequest(collections, id: id)
        tab.savedRequestID = nil
        persistCollections()
        persistTabs()
        sidebarSelectedRow = -1
        rebuildSidebar()
        reloadTabs()
        purgeImportedProfiles()
        CaptureToast.shared.show("已删除「\(request.name)」", symbol: "trash")
    }

    // MARK: - Sending

    @objc private func urlFieldSubmitted() {
        sendClicked()
    }

    @objc fileprivate func sendClicked() {
        if isSending {
            // The button doubles as 取消, and one request may be in flight per
            // window. When it belongs to a BACKGROUND tab, clicking 发送 here must
            // retire THAT request into its own tab and then send this one —
            // writing the cancellation into the active tab used to blame a tab
            // that never sent anything, and the generation bump dropped the real
            // result without a trace.
            let owner = sendingTabID
            cancelRequestIfNeeded()
            if let owner { store(presentation: nil, failure: "请求已取消", tabID: owner) }
            if owner == activeTabID { return }
        }
        commitActiveTab()
        guard let tab = activeTab() else { return }
        guard tab.spec.resolvedURL() != nil else {
            // `URL(string:)` rejects braces, so an unresolved `{{var}}` from an
            // import looks like a broken URL with no explanation.
            setRequestStatus(tab.spec.url.contains("{{")
                ? "URL 无效：存在未定义的 {{变量}}"
                : "请输入有效的 URL", color: .systemRed)
            window?.makeFirstResponder(urlField)
            return
        }
        // CFNetwork silently truncates a header value at the first newline, which
        // turns a pasted multi-line value into a bogus extra header — name it
        // instead of sending something the user cannot see.
        if let broken = tab.spec.activeHeaders.first(where: {
            $0.value.contains("\n") || $0.value.contains("\r") || $0.key.contains(" ")
        }) {
            setRequestStatus("请求头「\(broken.key)」含换行或空格，无法发送", color: .systemRed)
            section = Section.headers
            sectionTab.select(index: section.rawValue, notify: false)
            applySectionVisibility()
            return
        }
        setRequestStatus("")
        store.saveLastRequest(tab.spec)
        // Resolve the attached auth profile NOW (Keychain read on the main actor)
        // and fold it into an EXECUTION-ONLY copy of the spec — the persisted
        // spec keeps just the profile id, so a secret never reaches UserDefaults.
        let authInjections = authStore.injections(profileID: tab.spec.authProfileID)
        if let bad = authInjections.first(where: {
            $0.realValue.contains("\n") || $0.realValue.contains("\r")
        }) {
            setRequestStatus("鉴权「\(bad.name)」的值含换行，无法发送", color: .systemRed)
            return
        }
        let execSpec = APIAuthResolver.applyAuth(tab.spec, injections: authInjections)
        requestGeneration += 1
        let generation = requestGeneration
        isSending = true
        sendingTabID = tab.id
        tab.response = nil
        tab.failureText = nil
        beginLoadingUI()

        let spec = execSpec
        let tabID = tab.id
        requestTask = Task { [weak self] in
            do {
                let response = try await APIExecutor.execute(spec)
                let presentation = await Task.detached(priority: .userInitiated) {
                    APIResponsePresentation.make(from: response)
                }.value
                guard let self, self.requestGeneration == generation else { return }
                self.finishLoadingUI()
                self.store(presentation: presentation, failure: nil, tabID: tabID)
            } catch {
                guard let self, self.requestGeneration == generation else { return }
                self.finishLoadingUI()
                if case APIExecutorError.cancelled = error {
                    self.store(presentation: nil, failure: "请求已取消", tabID: tabID)
                } else {
                    self.store(presentation: nil, failure: error.localizedDescription, tabID: tabID)
                }
            }
            if let self, self.requestGeneration == generation {
                self.requestTask = nil
            }
        }
    }

    /// Responses belong to the tab that issued the request, so a background tab
    /// keeps its result even after the user switches away.
    private func store(presentation: APIResponsePresentation?, failure: String?, tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.response = presentation
        tab.failureText = failure
        // Only the VISIBLE tab may drive the shared response widgets: `hasResponse`
        // is their state, and setting it from a background result used to hide the
        // active tab's empty-state hint and leave a blank pane.
        if tab.id == activeTabID { renderResponse(for: tab) }
        reloadTabs()
    }

    private func cancelRequestIfNeeded() {
        requestTask?.cancel()
        requestTask = nil
        requestGeneration += 1
        isSending = false
        sendingTabID = nil
        updateSendButton(title: "发送", symbol: "paperplane.fill")
        if isLoading {
            isLoading = false
            loadingSpinner.stopAnimation(nil)
        }
    }

    private func updateSendButton(title: String, symbol: String) {
        sendButton.title = title
        sendButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    private var hasResponse = false
    private var isLoading = false

    private func beginLoadingUI() {
        isLoading = true
        hasResponse = false
        updateSendButton(title: "取消", symbol: "xmark")
        responseStatusLabel.isHidden = false
        responseStatusLabel.stringValue = "请求中…"
        responseStatusLabel.textColor = .secondaryLabelColor
        responseMetaLabel.stringValue = ""
        responseEmptyLabel.stringValue = "请求中…"
        responseEmptyLabel.textColor = .secondaryLabelColor
        responseEmptyStack.isHidden = false
        loadingSpinner.startAnimation(nil)
        responseOutline.enclosingScrollView?.isHidden = true
        responseTextView.enclosingScrollView?.isHidden = true
        viewModeControl.isEnabled = false
        expandAllButton.isEnabled = false
        collapseAllButton.isEnabled = false
        copyResponseButton.isEnabled = false
        updateSectionCounts()
    }

    private func finishLoadingUI() {
        isLoading = false
        isSending = false
        sendingTabID = nil
        loadingSpinner.stopAnimation(nil)
        updateSendButton(title: "发送", symbol: "paperplane.fill")
    }

    // MARK: - Response presentation

    private func resetResponseUI() {
        hasResponse = false
        isLoading = false
        responseTreeRoot = nil
        responseTreeNote = nil
        viewModeControl.toolTip = nil
        // No response yet ⇒ no status. Left visible, 「尚未发送」 sat in the same
        // 13-pt semibold row as the Body / Headers tabs and read as a third tab.
        responseStatusLabel.isHidden = true
        responseMetaLabel.isHidden = true
        responseStatusLabel.stringValue = "尚未发送"
        responseStatusLabel.textColor = .secondaryLabelColor
        responseMetaLabel.stringValue = ""
        responseEmptyLabel.stringValue = "发送请求后，响应会显示在这里"
        responseEmptyLabel.textColor = .secondaryLabelColor
        responseEmptyStack.isHidden = false
        loadingSpinner.stopAnimation(nil)
        responseOutline.enclosingScrollView?.isHidden = true
        responseTextView.enclosingScrollView?.isHidden = true
        responseTextView.string = ""
        responseOutline.reloadData()
        viewModeControl.isEnabled = false
        expandAllButton.isEnabled = false
        collapseAllButton.isEnabled = false
        copyResponseButton.isEnabled = false
        updateResponseTabCount(headers: 0)
        updateSectionCounts()
    }

    private func renderResponse(for tab: APIOpenTab) {
        if let presentation = tab.response {
            apply(presentation: presentation)
            return
        }
        if let failure = tab.failureText {
            presentEmptyState(message: failure,
                              color: failure == "请求已取消" ? .secondaryLabelColor : .systemRed,
                              status: failure == "请求已取消" ? "已取消" : "请求失败",
                              statusColor: failure == "请求已取消" ? .secondaryLabelColor : .systemRed)
            return
        }
        resetResponseUI()
    }

    private func apply(presentation: APIResponsePresentation) {
        hasResponse = true
        responseTreeRoot = presentation.jsonRoot.map { APIJSONNode(key: nil, value: $0) }
        responseTreeNote = responseTreeRoot == nil ? presentation.treeNote : nil
        responseStatusLabel.isHidden = false
        responseMetaLabel.isHidden = false
        responseStatusLabel.stringValue = "\(presentation.statusCode) \(presentation.statusText)"
        responseStatusLabel.textColor = Self.statusColor(presentation.statusCode)
        var meta = "耗时 \(Self.durationText(presentation.duration)) · \(Self.sizeText(presentation.byteCount))"
        if let contentType = presentation.contentType, !contentType.isEmpty {
            let short = contentType.split(separator: ";").first.map(String.init) ?? contentType
            meta += " · \(short)"
        }
        if let note = responseTreeNote { meta += " · \(note)" }
        responseMetaLabel.stringValue = meta
        viewModeControl.toolTip = responseTreeNote

        updateResponseTabCount(headers: presentation.headersText
            .split(separator: "\n", omittingEmptySubsequences: true).count)

        responseTab = 0
        responseTabStrip.select(index: 0, notify: false)
        responseViewMode = responseTreeRoot != nil ? 0 : 1
        viewModeControl.selectedSegment = responseViewMode

        responseOutline.reloadData()
        responseOutline.expandItem(nil)
        responseEmptyStack.isHidden = true
        applyResponseVisibility()
        updateSectionCounts()
    }

    private func presentEmptyState(message: String, color: NSColor,
                                   status: String, statusColor: NSColor) {
        hasResponse = false
        isLoading = false
        responseTreeRoot = nil
        responseTreeNote = nil
        viewModeControl.toolTip = nil
        responseStatusLabel.isHidden = false
        responseStatusLabel.stringValue = status
        responseStatusLabel.textColor = statusColor
        responseMetaLabel.stringValue = ""
        responseEmptyLabel.stringValue = message
        responseEmptyLabel.textColor = color
        responseEmptyStack.isHidden = false
        loadingSpinner.stopAnimation(nil)
        responseOutline.enclosingScrollView?.isHidden = true
        responseTextView.enclosingScrollView?.isHidden = true
        viewModeControl.isEnabled = false
        expandAllButton.isEnabled = false
        collapseAllButton.isEnabled = false
        copyResponseButton.isEnabled = false
        updateResponseTabCount(headers: 0)
        updateSectionCounts()
    }

    private func applyResponseVisibility() {
        let showHeaders = responseTab == 1
        let treeAvailable = responseTreeRoot != nil
        let showTree = hasResponse && !showHeaders && responseViewMode == 0 && treeAvailable
        let showText = hasResponse && !showTree
        responseEmptyStack.isHidden = hasResponse
        responseOutline.enclosingScrollView?.isHidden = !showTree
        responseTextView.enclosingScrollView?.isHidden = !showText
        if showText {
            if showHeaders {
                responseTextView.string = activeTab()?.response?.headersText ?? ""
            } else {
                responseTextView.string = activeTab()?.response?.bodyDisplayText ?? ""
            }
            responseTextView.scrollToBeginningOfDocument(nil)
        }
        viewModeControl.isEnabled = hasResponse && treeAvailable && !showHeaders
        // Up to 20 MB the tree browses fine because children are built per branch, but
        // a recursive expand walks and rows the ENTIRE graph — that is a beachball, so
        // past the smaller limit the button says so instead of freezing the window.
        let expandAllSafe = (activeTab()?.response?.byteCount ?? 0)
            <= APIResponsePresentation.expandAllByteLimit
        expandAllButton.isEnabled = showTree && expandAllSafe
        expandAllButton.toolTip = expandAllSafe ? nil
            : "响应较大，全部展开会一次生成上百万行；请逐层展开或用搜索定位。"
        collapseAllButton.isEnabled = showTree
        if hasResponse {
            copyResponseButton.isEnabled = showHeaders
                ? !(activeTab()?.response?.headersText ?? "").isEmpty
                : activeTab()?.response?.bodyRawText != nil
        } else {
            copyResponseButton.isEnabled = false
        }
        activeTab()?.responseTab = responseTab
        activeTab()?.responseViewMode = responseViewMode
        updateSectionCounts()
    }

    @objc private func responseViewModeChanged() {
        responseViewMode = viewModeControl.selectedSegment
        applyResponseVisibility()
    }

    @objc private func expandAllClicked() {
        guard responseTreeRoot != nil else { return }
        guard (activeTab()?.response?.byteCount ?? 0) <= APIResponsePresentation.expandAllByteLimit
        else {
            CaptureToast.shared.show("响应较大，请逐层展开", symbol: "exclamationmark.triangle")
            return
        }
        responseOutline.expandItem(nil, expandChildren: true)
    }

    @objc private func collapseAllClicked() {
        guard responseTreeRoot != nil else { return }
        responseOutline.collapseItem(nil, collapseChildren: true)
    }

    @objc private func copyResponseClicked() {
        guard let response = activeTab()?.response else { return }
        let headers = responseTab == 1
        let text = headers ? response.headersText : (response.bodyRawText ?? "")
        // A whole-response copy of nothing would still clear the pasteboard — the user
        // loses what they had copied and gets 「已复制响应」. Single JSON values are allowed
        // to be empty (复制值 on `{"note": ""}`), so this guard lives at this call site.
        guard !text.isEmpty else {
            CaptureToast.shared.show(headers ? "没有响应头可复制" : "响应体为空",
                                     symbol: "exclamationmark.triangle")
            return
        }
        copyResponseText(text, toast: "已复制响应")
    }

    // MARK: - Response body context menu

    /// Right-click on a response JSON row: the toolbar 复制 only hands over the
    /// whole body, which is useless for one field of a large payload.
    private func installResponseContextMenu() {
        responseContextMenu.delegate = self
        // Manual enabling in `menuNeedsUpdate`; auto-enabling would re-validate
        // every item against the responder chain and override it.
        responseContextMenu.autoenablesItems = false
        for (title, action) in [
            ("复制值", #selector(copyResponseNodeValue(_:))),
            ("复制子树 JSON", #selector(copyResponseNodeSubtree(_:))),
            ("复制键", #selector(copyResponseNodeKey(_:))),
            ("复制路径", #selector(copyResponseNodePath(_:))),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            responseContextMenu.addItem(item)
        }
        responseContextMenu.addItem(.separator())
        let whole = NSMenuItem(title: "复制整个响应体",
                               action: #selector(copyResponseClicked),
                               keyEquivalent: "")
        whole.target = self
        responseContextMenu.addItem(whole)
        responseOutline.menu = responseContextMenu
    }

    private func updateResponseContextMenu(_ menu: NSMenu) {
        let node = clickedResponseNode()
        for item in menu.items {
            switch item.action {
            case #selector(copyResponseNodeKey(_:)):
                item.isEnabled = node?.key != nil
            case #selector(copyResponseClicked):
                item.isEnabled = activeTab()?.response?.bodyRawText != nil
            default:
                item.isEnabled = node != nil
            }
        }
    }

    private func clickedResponseNode() -> APIJSONNode? {
        let row = responseOutline.clickedRow
        guard row >= 0 else { return nil }
        return responseOutline.item(atRow: row) as? APIJSONNode
    }

    @objc private func copyResponseNodeValue(_ sender: Any?) {
        guard let node = clickedResponseNode() else { return }
        copyResponseText(node.value.scalarText, toast: "已复制值")
    }

    @objc private func copyResponseNodeSubtree(_ sender: Any?) {
        guard let text = clickedResponseNode()?.value.prettyJSON else { return }
        copyResponseText(text, toast: "已复制子树 JSON")
    }

    @objc private func copyResponseNodeKey(_ sender: Any?) {
        guard let key = clickedResponseNode()?.key else { return }
        copyResponseText(key, toast: "已复制键名")
    }

    @objc private func copyResponseNodePath(_ sender: Any?) {
        guard let node = clickedResponseNode() else { return }
        copyResponseText(responseNodePath(node), toast: "已复制路径")
    }

    /// Dotted path from the response root — array indexes become `[n]`, so a row
    /// reads as `data.users[0].email` and can be pasted straight into jq / a test.
    private func responseNodePath(_ node: APIJSONNode) -> String {
        // Bracket vs dot follows the PARENT's container kind, not the key's shape:
        // an object with a numeric key (`{"2024": …}`) must read as `.2024`, since
        // `[2024]` describes an index that does not exist once pasted into jq.
        var segments: [(key: String, index: Bool)] = []
        var current: Any? = node
        while let step = current as? APIJSONNode {
            let parent = responseOutline.parent(forItem: step) as? APIJSONNode
            if let key = step.key {
                segments.append((key, parent?.value.isArray ?? false))
            }
            current = parent
        }
        var path = ""
        for segment in segments.reversed() {
            if segment.index {
                path += "[\(segment.key)]"
            } else {
                path += path.isEmpty ? segment.key : ".\(segment.key)"
            }
        }
        return path
    }

    private func copyResponseText(_ text: String, toast: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // An empty JSON value (`{"note": ""}`) must still copy: the old
        // `!text.isEmpty` guard made 复制值 do nothing at all — no write and no
        // toast, indistinguishable from a broken menu item.
        pasteboard.setString(text, forType: .string)
        CaptureToast.shared.show(toast, symbol: "doc.on.doc")
    }

    private static func statusColor(_ code: Int) -> NSColor {
        switch code {
        case 200..<300: return .systemGreen
        case 300..<400: return .systemBlue
        case 400..<500: return .systemOrange
        default: return .systemRed
        }
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        if seconds >= 1 {
            return String(format: "%.2f s", seconds)
        }
        return "\(Int((seconds * 1000).rounded())) ms"
    }

    private static func sizeText(_ bytes: Int) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.2f MB", Double(bytes) / 1_048_576)
        }
        if bytes >= 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024)
        }
        return "\(bytes) B"
    }

    // MARK: - Field editing notifications

    func controlTextDidChange(_ notification: Notification) {
        guard let object = notification.object as? NSView else { return }
        if object === urlField {
            let flat = Self.oneLine(urlField.stringValue)
            if flat != urlField.stringValue { urlField.stringValue = flat }
            paramFields = APIQueryParams.parse(from: urlField.stringValue)
            rebuildParamRows()
            activeTab()?.spec = currentSpec()
            updateSectionCounts()
            reloadTabs()
        } else if object === searchField {
            rebuildSidebar()
        }
    }

    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === bodyTextView else { return }
        activeTab()?.spec = currentSpec()
        updateSectionCounts()
        reloadTabs()
    }

    // MARK: - cURL import sheet

    @objc fileprivate func openCurlSheet() {
        guard let parent = window, curlSheetWindow == nil else { return }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                             styleMask: [.titled],
                             backing: .buffered, defer: false)
        sheet.title = "识别 cURL"
        sheet.isReleasedWhenClosed = false
        let content = CurlSheetContentView(frame: NSRect(x: 0, y: 0, width: 560, height: 400))
        content.controller = self
        sheet.contentView = content

        curlTextView.font = Theme.mono()
        curlTextView.isRichText = false
        curlTextView.allowsUndo = true
        curlTextView.backgroundColor = .textBackgroundColor
        curlTextView.isAutomaticQuoteSubstitutionEnabled = false
        curlTextView.isAutomaticDashSubstitutionEnabled = false
        curlTextView.isAutomaticTextReplacementEnabled = false
        curlTextView.textContainerInset = NSSize(width: 6, height: 6)
        curlTextView.string = ""
        prepareEditor(curlTextView)
        if let paste = NSPasteboard.general.string(forType: .string),
           paste.lowercased().contains("curl") {
            curlTextView.string = paste
        }
        let scroll = makeRoundedScroll(for: curlTextView)

        curlStatusLabel.font = Theme.caption()
        curlStatusLabel.textColor = .systemRed
        curlStatusLabel.maximumNumberOfLines = 3
        curlStatusLabel.stringValue = ""

        let hint = Theme.hint("粘贴 curl 命令（支持 Chrome / Safari 的「复制为 cURL」），识别后会自动填入请求方法、URL、请求头和请求体。")
        let cancelButton = Theme.button("取消")
        cancelButton.target = self
        cancelButton.action = #selector(curlCancelClicked)
        let parseButton = Theme.primaryButton("识别并填入", symbol: "checkmark")
        parseButton.target = self
        parseButton.action = #selector(curlParseClicked)
        let buttonRow = NSStackView(views: [spacerView(), cancelButton, parseButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10

        for subview in [hint, scroll, curlStatusLabel, buttonRow] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: curlStatusLabel.topAnchor, constant: -8),

            curlStatusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            curlStatusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            curlStatusLabel.bottomAnchor.constraint(equalTo: buttonRow.topAnchor, constant: -8),

            buttonRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            buttonRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            buttonRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])

        curlSheetWindow = sheet
        parent.beginSheet(sheet) { [weak self] _ in
            self?.curlSheetWindow = nil
        }
        sheet.makeFirstResponder(curlTextView)
    }

    fileprivate func closeCurlSheet() {
        guard let sheet = curlSheetWindow else { return }
        if let parent = window, sheet.sheetParent === parent {
            parent.endSheet(sheet)
        } else {
            sheet.orderOut(nil)
        }
        curlSheetWindow = nil
        curlTextView.string = ""
        curlStatusLabel.stringValue = ""
    }

    @objc fileprivate func curlCancelClicked() {
        closeCurlSheet()
    }

    @objc fileprivate func curlParseClicked() {
        do {
            let result = try CurlParser.parse(curlTextView.string)
            closeCurlSheet()
            commitActiveTab()
            guard let tab = activeTab() else { return }
            tab.savedRequestID = nil
            // Same contract as the collection import: a `-H "Authorization: …"` pasted
            // in from a command line must not be persisted as plaintext request data,
            // and only a profile-held secret can be redacted out of a code export.
            let secrets = APIImportSecrets.extract(from: result.spec,
                                                   profileName: "\(result.spec.suggestedName) 导入凭证")
            if let profile = secrets.profile { authStore.save(profile) }
            let spec = secrets.spec
            tab.spec = spec
            tab.name = spec.suggestedName
            editingRequestName = tab.name
            persistTabs()
            purgeImportedProfiles()
            apply(spec: spec)
            // Land where the curl payload actually is: a body-bearing command
            // should show its body, a plain GET its query params.
            section = spec.bodyMode == .none ? .params : .body
            sectionTab.select(index: section.rawValue, notify: false)
            applySectionVisibility()
            reloadTabs()
            var notes = result.warnings
            if secrets.profile != nil {
                notes.append("凭证已移入认证档案（Keychain）")
            }
            if notes.isEmpty {
                setRequestStatus("已从 cURL 识别并填入")
            } else {
                setRequestStatus("已从 cURL 识别并填入（\(notes.joined(separator: "；"))）",
                                 color: .systemOrange)
            }
            window?.makeFirstResponder(urlField)
        } catch {
            curlStatusLabel.stringValue = error.localizedDescription
            curlStatusLabel.textColor = .systemRed
        }
    }

    // MARK: - Frame persistence

    /// Flipped false in `windowWillClose`; a window that has begun closing must not
    /// rewrite its rect from the animation's intermediate geometry.
    private var persistsFrame = true

    private func saveFrame() {
        guard persistsFrame, let window, !window.isMiniaturized else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameKey)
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
        // A rect wider/taller than the display (saved on a bigger monitor, then unplugged)
        // makes the origin clamp below resolve PAST the visible minimum: `maxX - width`
        // goes negative, so the title bar itself lands off-screen and the window cannot be
        // dragged back. Fit it first, then re-position.
        clamped.size.width = min(clamped.size.width, visible.width)
        clamped.size.height = min(clamped.size.height, visible.height)
        clamped.origin.x = min(max(clamped.origin.x, visible.minX), visible.maxX - clamped.width)
        clamped.origin.y = min(max(clamped.origin.y, visible.minY), visible.maxY - clamped.height)
        window.setFrame(clamped, display: false)
    }
}

// MARK: - Outline views (sidebar tree + response tree)

extension APIWindowController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if outlineView === sidebarOutline {
            if let node = item as? APITreeNode { return node.children.count }
            return treeNodes.count
        }
        // MUST descend from `item`: answering with the ROOT's children for every
        // node makes `expandItem(nil, expandChildren: true)` recurse until the
        // stack overflows (the whole app dies on 全部展开).
        if let node = item as? APIJSONNode { return node.children.count }
        guard item == nil else { return 0 }
        return responseTreeRoot?.children.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let children: [Any]
        if outlineView === sidebarOutline {
            if let node = item as? APITreeNode {
                children = node.children
            } else if item == nil {
                children = treeNodes
            } else {
                children = []
            }
        } else if let node = item as? APIJSONNode {
            children = node.children
        } else {
            children = item == nil ? (responseTreeRoot?.children ?? []) : []
        }
        guard index >= 0, index < children.count else { return NSNull() }
        return children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if outlineView === sidebarOutline {
            return (item as? APITreeNode)?.children.isEmpty == false
        }
        return (item as? APIJSONNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?,
                     item: Any) -> NSView? {
        if outlineView === sidebarOutline {
            guard let node = item as? APITreeNode else { return nil }
            let cell = (outlineView.makeView(withIdentifier: Self.sidebarCellID, owner: self)
                        as? APISidebarRowView) ?? APISidebarRowView()
            cell.configure(node: node, selected: outlineView.selectedRow == outlineView.row(forItem: item))
            return cell
        }
        guard let node = item as? APIJSONNode else { return nil }
        let cell = (outlineView.makeView(withIdentifier: Self.jsonCellID, owner: self)
                    as? APIJSONRowView) ?? APIJSONRowView()
        cell.configure(node: node)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let outline = notification.object as? NSOutlineView, outline === sidebarOutline else {
            return
        }
        let previous = sidebarSelectedRow
        let row = outline.selectedRow
        sidebarSelectedRow = row
        // `selectionHighlightStyle = .none` means AppKit never repaints the
        // deselected row, so the accent background would stick to both.
        refreshSidebarRow(outline, previous)
        refreshSidebarRow(outline, row)
        guard row >= 0, let node = outline.item(atRow: row) as? APITreeNode,
              case .request(let request) = node.kind else { return }
        // `rebuildSidebar` re-selects the open request programmatically; re-opening
        // it would reset the editor and drop unsaved typing.
        guard activeTab()?.savedRequestID != request.id else { return }
        openRequest(request)
    }

    private func refreshSidebarRow(_ outline: NSOutlineView, _ row: Int) {
        guard row >= 0,
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false)
                as? APISidebarRowView,
              let node = outline.item(atRow: row) as? APITreeNode else { return }
        cell.configure(node: node, selected: outline.selectedRow == row)
    }
}

// MARK: - Supporting types

/// Plain pane holder for the split views. `NSViewController(view:size:)` is a
/// deprecated implicitly-unwrapped initializer, so the panes are installed
/// through `loadView` instead.
final class APIPaneViewController: NSViewController {
    private let rootView: NSView

    init(view: NSView) {
        rootView = view
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() { view = rootView }
}

/// One open request tab: its own spec, name, saved-request link and last
/// response, so switching tabs never loses work.
final class APIOpenTab {
    let id = UUID()
    var savedRequestID: UUID?
    var name = "新建请求"
    var spec: APIRequestSpec
    var response: APIResponsePresentation?
    var failureText: String?
    var section = 0
    var responseTab = 0
    var responseViewMode = 0

    init(spec: APIRequestSpec) {
        self.spec = spec
    }
}

/// Persisted tab list (responses are deliberately not stored).
nonisolated struct APIPersistedTabState: Codable {
    var savedRequestID: UUID?
    var name: String
    var spec: APIRequestSpec
}

/// Represented object for sidebar context-menu items. The owning ids come from
/// the tree node itself, which knows both while the menu is being built.
final class APISidebarTarget: NSObject {
    let collectionID: UUID
    let folderID: UUID?
    let requestID: UUID?

    init(node: APITreeNode) {
        switch node.kind {
        case .collection(let id, _, _):
            collectionID = id
            folderID = nil
            requestID = nil
        case .folder(let id, _, _):
            collectionID = node.collectionID
            folderID = id
            requestID = nil
        case .request(let request):
            collectionID = node.collectionID
            folderID = node.folderID
            requestID = request.id
        }
    }

    init(collectionID: UUID, folderID: UUID?, requestID: UUID?) {
        self.collectionID = collectionID
        self.folderID = folderID
        self.requestID = requestID
    }
}

/// Popup row for the 保存 target.
final class APISaveTarget: NSObject {
    let collectionID: UUID
    let folderID: UUID?
    let title: String

    init(collectionID: UUID, folderID: UUID?, title: String) {
        self.collectionID = collectionID
        self.folderID = folderID
        self.title = title
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Window / sheet key handling

private final class APIContentView: NSView {
    fileprivate weak var controller: APIWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape: leave the field first, close only when idle
            let responder = window?.firstResponder
            let isEditingText = responder is NSTextView
                || (responder is NSTextField && (responder as? NSTextField)?.isEditable == true)
            if isEditingText {
                window?.makeFirstResponder(nil)
                return true
            }
            controller?.closeAndRelease()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command),
           event.keyCode == 13 || event.keyCode == 12 { // W or Q
            controller?.closeAndRelease()
            return true
        }
        if flags.contains(.command), event.keyCode == 36 { // ⌘⏎ = 发送
            controller?.sendClicked()
            return true
        }
        if flags == .command, event.keyCode == 1 { // ⌘S = 保存
            controller?.saveRequestClicked()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class CurlSheetContentView: NSView {
    fileprivate weak var controller: APIWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            controller?.curlCancelClicked()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), event.keyCode == 36 || event.keyCode == 76 { // ⌘⏎
            controller?.curlParseClicked()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
