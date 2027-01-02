//
//  NoteWindowController.swift
//  jj-type
//
//  快捷笔记 — three columns, like Apple Notes: 文件夹 / 便签列表 / 正文.
//
//  Why this replaced the HUD. The panel could not EDIT a note at all — its store
//  call for replacing a body (`NoteStore.update`) was never invoked anywhere — so a
//  note was write-once and a typo meant deleting and re-typing it (which left two
//  rows behind). It also dismissed on any outside click, so text could never be
//  copied INTO a note from another app, and its two states were mutually exclusive:
//  the list hid while writing, the editor hid while browsing. Every notes app people
//  actually keep using (Apple Notes, Bear, flomo) puts the list and the body on one
//  screen in a normal, draggable, resizable window with autosave; that is this.
//
//  Why three columns and rich text now. Two columns left 文件夹 nowhere to live, and
//  a plain-text body cannot hold an image, a table or a heading — which is what
//  people actually want from a notes app. The body is a rich `NSTextView` driven by
//  `NoteFormatToolbar`; the store keeps a plain projection for the list/search and a
//  markdown sidecar plus image files for the rich body (RTFD is unwritable on this
//  SDK, see NoteRichText's header).
//
//  Four contracts hold it together:
//   1. editing IS saving. No save button, no draft state to lose: the body commits
//      on a debounce, and synchronously before a row switch, a scope switch, a window
//      close, a resignKey or termination.
//   2. ⌥N still starts a fresh note immediately — instant capture is the reason the
//      HUD existed. The row only enters the list once there is text to store, so a
//      stray ⌥N never leaves an empty note behind.
//   3. the store is the only source of truth. Sidebar counts, list rows, the meta line
//      and the tag chips are projections of `store.search(query, in: scope)` +
//      `selectedID`; no note content is cached in the UI.
//   4. 最近删除 is read-only. The bin never edits, never re-bins and never re-pins:
//      its two commands are 恢复 and 彻底删除.
//
//  Window behaviour follows the tool-window rule settled on 2026-12-30: `.floating`
//  (a note stays visible while you work elsewhere) and NOT `.canJoinAllSpaces` (it
//  lives on the Space it was opened on, and ⌥N summons it to the current one).
//

import AppKit
import UniformTypeIdentifiers

@MainActor
final class NoteWindowController: NSWindowController, NSWindowDelegate {
    // MARK: - Persistence keys

    private static let folderWidthKey = "jjtype.notes.folderWidth"
    private static let listWidthKey = "jjtype.notes.listWidth"
    private static let selectedIDKey = "jjtype.notes.selectedID"

    // MARK: - Metrics

    private static let defaultSize = NSSize(width: 1160, height: 680)
    /// Three columns plus a readable body: below this the sidebar or the list would
    /// have to overlap, so the window stops instead.
    private static let minimumSize = NSSize(width: 900, height: 480)
    private static let folderWidth: CGFloat = 190
    private static let folderMinimumWidth: CGFloat = 150
    private static let folderMaximumWidth: CGFloat = 300
    private static let listWidth: CGFloat = 300
    private static let listMinimumWidth: CGFloat = 230
    private static let listMaximumWidth: CGFloat = 460
    /// Title + optional excerpt + meta at 13/11/11 pt with 9 pt of headroom; anything
    /// tighter and the three lines read as one block.
    private static let rowHeight: CGFloat = 68
    /// A one-line note has nothing to fold, so it must not pay for the excerpt slot.
    private static let shortRowHeight: CGFloat = 48

    /// Autosave debounce. Long enough that continuous typing never touches the disk,
    /// short enough that a note is committed well before the user could switch rows.
    private static let saveDelay: TimeInterval = 0.5

    // MARK: - State

    private let store = NoteStore.shared

    /// Which notebook the list column is showing (a smart scope or one folder).
    private var scope: NoteScope = .all
    /// Rows currently listed (scope + search already applied).
    private var rows: [Note] = []
    /// The note whose body is on screen (the primary row), or nil while composing.
    private var selectedID: UUID?
    /// All selected rows for multi-selection (Apple Notes supports ⇧ / ⌘ / ⌘A).
    /// `selectedID` is always the primary member whose body is displayed.
    private var selectedIDs: Set<UUID> = []
    /// True while the editor holds an unsaved NEW note (no row exists yet).
    private var composing = false
    /// Guards `textDidChange` while a body is loaded programmatically.
    private var loadingBody = false
    /// The plain projection currently on disk for the body on screen — the equality
    /// test that keeps an autosave from reloading (and re-caret-ing) the editor.
    private var committedProjection = ""
    private var hasPendingSave = false
    /// True while `refreshList` drives the table, so the selection callback it
    /// provokes does not re-enter the load path.
    private var isReloadingList = false
    /// The note whose body the editor currently holds. A selection switch must
    /// reload the body whenever this differs from the new row — even when both
    /// notes happen to share the same plain text (two identical drafts, or a
    /// rich note next to a plain one with the same words).
    private var loadedBodyID: UUID?
    private var keyMonitor: Any?
    private var chipSignature = ""
    private var ocrGeneration = 0

    // MARK: - Folder column

    private let folderTitle = NSTextField(labelWithString: "文件夹")
    private let folderScroll = NSScrollView()
    private let folderList = NoteSidebarList()
    private let newFolderButton = Theme.iconButton(symbol: "folder.badge.plus",
                                                   toolTip: "新建文件夹")
    private let upFolderButton = Theme.iconButton(symbol: "chevron.up", toolTip: "上移文件夹")
    private let downFolderButton = Theme.iconButton(symbol: "chevron.down", toolTip: "下移文件夹")

    // MARK: - List column

    private let searchField = NSSearchField()
    private let newButton = Theme.iconButton(symbol: "square.and.pencil", toolTip: "新建便签（⌘N）")
    private let chipStack = NSStackView()
    private let listScroll = NSScrollView()
    private let tableView = NSTableView()
    private let listMenu = NSMenu()
    private let statsLabel = NSTextField(labelWithString: "")
    private let listHint = NSTextField(labelWithString: "")

    // MARK: - Body column

    private let metaLabel = NSTextField(labelWithString: "")
    private let copyButton = Theme.iconButton(symbol: "doc.on.doc", toolTip: "复制全文（⇧⌘C）")
    private let pinButton = Theme.iconButton(symbol: "pin", toolTip: "置顶 / 取消置顶（⌘P）")
    private let deleteButton = Theme.iconButton(symbol: "trash", toolTip: "移到最近删除（⌘⌫）")
    private let restoreButton = Theme.iconButton(symbol: "arrow.uturn.backward", toolTip: "恢复这条便签")
    // `xmark.trash` is not a real SF Symbol on this SDK (the button rendered
    // 22 pt wide with a nil image — invisible and unclickable in 最近删除).
    private let purgeButton = Theme.iconButton(symbol: "trash.slash", toolTip: "彻底删除（⌘⌫）")
    private let moreButton = Theme.iconButton(symbol: "ellipsis", toolTip: "更多操作")
    private let formatToolbar = NoteFormatToolbar()
    private let bodyScroll = NSScrollView()
    private let bodyView = NoteBodyTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
    private let bodyPlaceholder = NotePassthroughLabel(frame: .zero)
    private let tagStack = NSStackView()
    private let emptyGroup = NSStackView()
    private let emptyGlyph = NSImageView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private let split = NSSplitView()
    private let folderPane = NSView()
    private let listPane = NSView()
    private let bodyPane = NSView()

    // MARK: - Lifecycle

    convenience init() {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 笔记"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.tabbingMode = .disallowed
        window.minSize = Self.minimumSize
        // Same level as the translation window; present() activates the app
        // to raise it. Stays on the Space it was opened on.
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        self.init(window: window)
        window.delegate = self
        window.contentViewController = NSViewController()
        window.contentViewController?.view = makeContentView()
        window.setFrameAutosaveName("jjtype.notes.window")
        restoreSplitWidths()
        Self.clampToVisibleScreen(window)

        let stored = UserDefaults.standard.string(forKey: Self.selectedIDKey) ?? ""
        selectedID = stored.isEmpty ? nil : UUID(uuidString: stored)
        if let selectedID { selectedIDs = [selectedID] }
        scope = store.savedScope

        NotificationCenter.default.addObserver(forName: .notesChanged,
                                               object: store, queue: .main) { [weak self] _ in
            // A notification block is not main-actor bound on this toolchain, and
            // `MainActor.assumeIsolated` inside one segfaulted here before — hop.
            Task { @MainActor [weak self] in self?.handleStoreChange() }
        }
    }

    // MARK: - Public API

    var isOnScreen: Bool { window?.isVisible == true }

    /// Opens the window. `startingNew` drops the editor straight into a fresh note,
    /// which is what ⌥N means: press it, type, walk away.
    func present(startingNew: Bool) {
        // A menu click can re-present an already-open window while the editor holds
        // un-committed text; commit first so the refresh below never reloads stale
        // disk text over what the user just typed.
        flushSave()
        composing = false
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        formatToolbar.activate()
        // `setPosition` needs a laid-out split view, and the persisted divider widths are
        // only meaningful once the panes exist.
        window?.contentView?.layoutSubtreeIfNeeded()
        applyPendingDividers()
        scope = store.savedScope
        rebuildSidebar()
        // The trash is read-only: its chrome must follow the restored scope before
        // the first body paints, or reopening in 最近删除 left the editor editable.
        applyScopeChrome()
        refreshList(selecting: selectedID)
        if startingNew {
            newNote()
        } else if let id = selectedID, rows.contains(where: { $0.id == id }) {
            selectRow(id)
        } else {
            selectRow(rows.first?.id)
        }
    }

    /// Single close path: commit what is typed, then hide.
    func closeAndRelease() {
        flushSave()
        removeKeyMonitor()
        persistSelection()
        formatToolbar.shutdown()
        window?.close()
    }

    /// Quit-time drain: a debounce must not outlive the process, and the store's
    /// coalesced IO queue needs draining too.
    func prepareForQuit() {
        flushSave()
        store.flushPendingWrites()
        removeKeyMonitor()
        formatToolbar.shutdown()
    }

    // MARK: - Layout

    private func makeContentView() -> NSView {
        // An explicit frame matters: assigning a zero-sized view as
        // `contentViewController.view` lets the window shrink to it, which is what
        // made the first screenshot pass come back 1000x540 instead of 1000x640.
        let root = NSView(frame: NSRect(origin: .zero, size: Self.defaultSize))

        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        // A frame-based split view puts each divider at the RUNNING TOTAL of the pane
        // frames before it, and every pane starts at `.zero` — so without these explicit
        // frames the first two columns collapse to 0 pt and only the body is left.
        folderPane.frame = NSRect(x: 0, y: 0, width: Self.folderWidth, height: Self.defaultSize.height)
        listPane.frame = NSRect(x: Self.folderWidth + 1, y: 0,
                                width: Self.listWidth, height: Self.defaultSize.height)
        bodyPane.frame = NSRect(x: Self.folderWidth + Self.listWidth + 2, y: 0,
                                width: Self.defaultSize.width - Self.folderWidth - Self.listWidth - 2,
                                height: Self.defaultSize.height)
        for pane in [folderPane, listPane, bodyPane] { split.addSubview(pane) }
        split.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        buildFolders(in: folderPane)
        buildList(in: listPane)
        buildDetail(in: bodyPane)
        return root
    }

    private func buildFolders(in pane: NSView) {
        folderTitle.font = Theme.sectionTitle()
        folderTitle.textColor = .secondaryLabelColor
        folderTitle.translatesAutoresizingMaskIntoConstraints = false

        folderScroll.hasVerticalScroller = true
        folderScroll.autohidesScrollers = true
        folderScroll.drawsBackground = false
        folderScroll.automaticallyAdjustsContentInsets = false
        folderScroll.horizontalScroller = nil
        folderScroll.hasHorizontalScroller = false
        // The list keeps its autoresizing mask, so it needs a real starting width — a zero frame
        // would leave the rows un-hittable until the first divider drag.
        folderList.frame = NSRect(x: 0, y: 0, width: Self.folderWidth, height: 0)
        folderScroll.documentView = folderList
        folderScroll.translatesAutoresizingMaskIntoConstraints = false
        folderList.onSelect = { [weak self] row in self?.scopeClicked(row) }
        folderList.onMenu = { [weak self] row in self?.menu(for: row) }
        folderList.onDrop = { [weak self] row, sender in
            self?.handleNoteDrop(row: row, sender: sender) ?? false
        }

        newFolderButton.target = self
        newFolderButton.action = #selector(newFolderClicked)
        upFolderButton.target = self
        upFolderButton.action = #selector(moveFolderUp)
        downFolderButton.target = self
        downFolderButton.action = #selector(moveFolderDown)

        for view in [folderTitle, folderScroll, newFolderButton, upFolderButton, downFolderButton] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            folderTitle.topAnchor.constraint(equalTo: pane.topAnchor, constant: 14),
            folderTitle.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),

            folderScroll.topAnchor.constraint(equalTo: folderTitle.bottomAnchor, constant: 8),
            folderScroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 4),
            folderScroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -2),
            folderScroll.bottomAnchor.constraint(equalTo: newFolderButton.topAnchor, constant: -8),

            newFolderButton.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 8),
            newFolderButton.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -10),
            upFolderButton.leadingAnchor.constraint(equalTo: newFolderButton.trailingAnchor, constant: 2),
            upFolderButton.centerYAnchor.constraint(equalTo: newFolderButton.centerYAnchor),
            downFolderButton.leadingAnchor.constraint(equalTo: upFolderButton.trailingAnchor, constant: 2),
            downFolderButton.centerYAnchor.constraint(equalTo: newFolderButton.centerYAnchor),
        ])
        rebuildSidebar()
    }

    /// Sidebar rows are built on demand (a dozen views at most) rather than kept in sync
    /// incrementally: a store change already re-reads counts, and rebuilding avoids the
    /// stale-count class of bug entirely.
    private func rebuildSidebar() {
        var items: [NoteSidebarRow] = [
            NoteSidebarRow(scope: .all, title: "所有便签", symbol: "note.text",
                           count: store.count(in: .all), selected: scope == .all),
            NoteSidebarRow(scope: .pinned, title: "置顶便签", symbol: "pin.fill",
                           count: store.count(in: .pinned), selected: scope == .pinned),
        ]
        if !store.folders.isEmpty {
            items.append(.sectionHeader("我的文件夹"))
            for folder in store.folders {
                items.append(NoteSidebarRow(scope: .folder(folder.id), title: folder.name,
                                           symbol: "folder",
                                           count: store.count(in: .folder(folder.id)),
                                           selected: scope == .folder(folder.id)))
            }
        }
        let trashed = store.count(in: .trash)
        if trashed > 0 {
            items.append(.sectionHeader("清理"))
            items.append(NoteSidebarRow(scope: .trash, title: "最近删除", symbol: "trash",
                                        count: trashed, selected: scope == .trash))
        }
        folderList.setRows(items)
        let hasFolder: Bool
        if case .folder = scope { hasFolder = true } else { hasFolder = false }
        upFolderButton.isEnabled = hasFolder
        downFolderButton.isEnabled = hasFolder
    }

    private func scopeClicked(_ row: NoteSidebarRow) {
        guard row.scope != scope else { return }
        flushSave()
        scope = row.scope
        store.savedScope = scope
        composing = false
        selectedID = nil
        selectedIDs = []
        chipSignature = ""
        rebuildSidebar()
        applyScopeChrome()
        refreshList(selecting: nil)
    }

    /// The bin is not an editing surface: no toolbar, no typing, only 恢复 / 彻底删除.
    private func applyScopeChrome() {
        let readOnly = scope.isTrash
        bodyView.isEditable = !readOnly
        formatToolbar.isHidden = readOnly
        restoreButton.isHidden = !readOnly
        purgeButton.isHidden = !readOnly
        pinButton.isHidden = readOnly
        deleteButton.isHidden = readOnly
        copyButton.isHidden = false
        updateToolbarEnabled(selectedID != nil)
    }

    // MARK: - List column

    private func buildList(in pane: NSView) {
        searchField.placeholderString = "搜索（原文 / 拼音 / #标签）"
        searchField.font = Theme.body()
        searchField.delegate = self
        searchField.sendsWholeSearchString = false
        searchField.translatesAutoresizingMaskIntoConstraints = false

        newButton.target = self
        newButton.action = #selector(newNoteClicked)

        chipStack.orientation = .horizontal
        chipStack.spacing = 6
        chipStack.alignment = .centerY
        chipStack.translatesAutoresizingMaskIntoConstraints = false

        tableView.dataSource = self
        tableView.delegate = self
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.rowHeight = Self.rowHeight
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        // Apple Notes' drag-onto-folder: without a source mask the table never starts a drag
        // session, so a note row could only ever be clicked, never pulled to a folder.
        tableView.setDraggingSourceOperationMask(.move, forLocal: true)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("note"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        listMenu.delegate = self
        tableView.menu = listMenu

        listScroll.documentView = tableView
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false
        listScroll.automaticallyAdjustsContentInsets = false
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        statsLabel.font = Theme.caption()
        statsLabel.textColor = .tertiaryLabelColor
        statsLabel.translatesAutoresizingMaskIntoConstraints = false

        listHint.stringValue = "⌘N 新建 · ⇧/⌘ 多选 · ⌘A 全选 · ⌘P 置顶 · ⌘⌫ 删除"
        listHint.font = Theme.caption()
        listHint.textColor = .tertiaryLabelColor
        listHint.lineBreakMode = .byTruncatingTail
        listHint.translatesAutoresizingMaskIntoConstraints = false

        for view in [searchField, newButton, chipStack, listScroll, statsLabel, listHint] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: pane.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 12),
            searchField.heightAnchor.constraint(equalToConstant: 24),

            newButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            newButton.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -10),
            newButton.leadingAnchor.constraint(greaterThanOrEqualTo: searchField.trailingAnchor,
                                               constant: 6),
            newButton.widthAnchor.constraint(equalToConstant: 26),
            newButton.heightAnchor.constraint(equalToConstant: 24),

            chipStack.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            chipStack.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 12),
            chipStack.trailingAnchor.constraint(lessThanOrEqualTo: pane.trailingAnchor, constant: -10),
            chipStack.heightAnchor.constraint(equalToConstant: 24),

            statsLabel.topAnchor.constraint(equalTo: chipStack.bottomAnchor, constant: 8),
            statsLabel.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            statsLabel.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -12),

            listScroll.topAnchor.constraint(equalTo: statsLabel.bottomAnchor, constant: 6),
            listScroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 6),
            listScroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -4),

            listHint.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            listHint.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -12),
            listHint.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -10),
            listScroll.bottomAnchor.constraint(equalTo: listHint.topAnchor, constant: -8),
        ])
    }

    private func buildDetail(in pane: NSView) {
        metaLabel.font = Theme.caption()
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.translatesAutoresizingMaskIntoConstraints = false

        copyButton.target = self
        copyButton.action = #selector(copySelectedNote)
        pinButton.target = self
        pinButton.action = #selector(pinSelectedNote)
        deleteButton.target = self
        deleteButton.action = #selector(deleteSelectedNote)
        restoreButton.target = self
        restoreButton.action = #selector(restoreSelectedNote)
        purgeButton.target = self
        purgeButton.action = #selector(purgeSelectedNote)
        moreButton.target = self
        moreButton.action = #selector(showMoreMenu)

        bodyScroll.hasVerticalScroller = true
        bodyScroll.autohidesScrollers = true
        bodyScroll.drawsBackground = false
        bodyScroll.automaticallyAdjustsContentInsets = false
        bodyScroll.translatesAutoresizingMaskIntoConstraints = false

        // Rich text is the whole point of the third column: `isRichText` is what lets
        // the toolbar write attributes, what makes ⌘V carry formatting, and — together
        // with `importsGraphics` — what lets a pasted image land as an attachment.
        bodyView.delegate = self
        bodyView.isRichText = true
        bodyView.importsGraphics = true
        bodyView.allowsUndo = true
        bodyView.font = NoteTypography.bodyFont()
        bodyView.textColor = .textColor
        bodyView.insertionPointColor = .labelColor
        bodyView.backgroundColor = .clear
        bodyView.drawsBackground = false
        bodyView.textContainerInset = NSSize(width: 14, height: 12)
        bodyView.isVerticallyResizable = true
        bodyView.isHorizontallyResizable = false
        bodyView.minSize = NSSize(width: 0, height: 0)
        bodyView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        bodyView.autoresizingMask = [.width]
        bodyView.textContainer?.widthTracksTextView = true
        bodyView.typingAttributes = [
            .font: NoteTypography.bodyFont(),
            .foregroundColor: NSColor.textColor,
        ]
        // A pasted/dropped image goes through the controller so its bytes are kept
        // verbatim (the stock graphics import re-encodes through TIFF).
        bodyView.onImageInsert = { [weak self] data, ext in
            self?.insertImage(data: data, fileExtension: ext) ?? false
        }
        // IME composition is not a `textDidChange`; without this the placeholder stayed
        // painted underneath the pinyin / wubi marked text.
        bodyView.onMarkedTextChange = { [weak self] in self?.updateBodyPlaceholder() }
        bodyScroll.documentView = bodyView

        formatToolbar.textView = bodyView
        formatToolbar.translatesAutoresizingMaskIntoConstraints = false
        formatToolbar.onChanged = { [weak self] in self?.scheduleCommit() }
        formatToolbar.onPickImage = { [weak self] in self?.pickImage() }
        formatToolbar.displayWidth = { [weak self] in self?.bodyDisplayWidth()
            ?? NoteRichText.nominalAttachmentWidth }

        bodyPlaceholder.stringValue = "记点什么…（首行就是标题，#词 自动归为标签）"
        bodyPlaceholder.font = NoteTypography.bodyFont()
        bodyPlaceholder.textColor = .placeholderTextColor

        tagStack.orientation = .horizontal
        tagStack.spacing = 6
        tagStack.alignment = .centerY
        tagStack.translatesAutoresizingMaskIntoConstraints = false

        emptyGroup.orientation = .vertical
        emptyGroup.alignment = .centerX
        emptyGroup.spacing = 10
        emptyGroup.translatesAutoresizingMaskIntoConstraints = false
        emptyGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 30, weight: .light)
        emptyGlyph.contentTintColor = .tertiaryLabelColor
        emptyGlyph.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.font = Theme.body()
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyGroup.addArrangedSubview(emptyGlyph)
        emptyGroup.addArrangedSubview(emptyLabel)

        for view in [metaLabel, copyButton, restoreButton, purgeButton, pinButton,
                     deleteButton, moreButton, formatToolbar, bodyScroll, tagStack,
                     emptyGroup, bodyPlaceholder] {
            pane.addSubview(view)
        }
        NSLayoutConstraint.activate([
            metaLabel.topAnchor.constraint(equalTo: pane.topAnchor, constant: 14),
            metaLabel.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 18),

            moreButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            moreButton.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -16),
            deleteButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            deleteButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -4),
            pinButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            pinButton.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -4),
            purgeButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            purgeButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -4),
            restoreButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            restoreButton.trailingAnchor.constraint(equalTo: purgeButton.leadingAnchor, constant: -4),
            copyButton.centerYAnchor.constraint(equalTo: metaLabel.centerYAnchor),
            copyButton.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -4),
            // The bin has no 置顶/删除 row, so copy must not be stranded behind them.
            copyButton.trailingAnchor.constraint(equalTo: restoreButton.leadingAnchor, constant: -4),
            copyButton.leadingAnchor.constraint(greaterThanOrEqualTo: metaLabel.trailingAnchor,
                                                constant: 12),

            formatToolbar.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 8),
            formatToolbar.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 16),
            formatToolbar.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -16),
            formatToolbar.heightAnchor.constraint(equalToConstant: NoteFormatToolbar.height),

            bodyScroll.topAnchor.constraint(equalTo: formatToolbar.bottomAnchor, constant: 4),
            bodyScroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            bodyScroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            bodyScroll.bottomAnchor.constraint(equalTo: tagStack.topAnchor, constant: -6),

            bodyPlaceholder.topAnchor.constraint(equalTo: bodyScroll.topAnchor, constant: 12),
            bodyPlaceholder.leadingAnchor.constraint(equalTo: bodyScroll.leadingAnchor, constant: 16),
            bodyPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: bodyScroll.trailingAnchor,
                                                      constant: -16),

            tagStack.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 16),
            tagStack.trailingAnchor.constraint(lessThanOrEqualTo: pane.trailingAnchor, constant: -14),
            tagStack.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -12),
            tagStack.heightAnchor.constraint(equalToConstant: 24),

            emptyGroup.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
            emptyGroup.topAnchor.constraint(equalTo: formatToolbar.bottomAnchor, constant: 40),
            emptyGroup.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])

        applyScopeChrome()
        updateToolbarEnabled(false)
        updateBodyPlaceholder()
    }

    // MARK: - List

    private func refreshList(selecting id: UUID? = nil) {
        let query = trimmedQuery()
        rows = store.search(query, in: scope)

        // Preserve multi-selection across a re-sort/filter, but never carry ids that
        // left the current rows. An explicit `id` becomes the primary row when it is
        // in the list; otherwise keep the previous primary if it is still selected.
        let visibleIDs = Set(rows.map(\.id))
        var wanted = selectedIDs.intersection(visibleIDs)
        if let id, visibleIDs.contains(id) { wanted.insert(id) }
        var primary = id.flatMap { visibleIDs.contains($0) ? $0 : nil }
        if primary == nil, let current = selectedID, wanted.contains(current) { primary = current }
        if wanted.isEmpty {
            if !composing, let first = rows.first {
                wanted = [first.id]
                primary = first.id
            } else {
                primary = nil
            }
        }
        if primary == nil {
            primary = rows.first(where: { wanted.contains($0.id) })?.id
        }
        selectedIDs = wanted
        selectedID = primary

        updateStats(query: query)
        updateChips()
        // RELOAD BEFORE SELECTING: `selectRowIndexes` posts
        // `tableViewSelectionDidChange` synchronously, and the cell repaint that
        // follows walks `rows` against a table still holding the previous count —
        // AppKit throws `NSTableViewException` ("Row index 5 out of row range")
        // instead of returning nil, and the swallowed exception stalls every
        // pending main-actor continuation (the note never appeared in the list).
        isReloadingList = true
        tableView.reloadData()
        let selectedIndices = IndexSet(rows.indices.filter { wanted.contains(rows[$0].id) })
        if !selectedIndices.isEmpty {
            tableView.selectRowIndexes(selectedIndices, byExtendingSelection: false)
        } else {
            selectedID = nil
            tableView.deselectAll(nil)
        }
        isReloadingList = false
        refreshCellSelection()

        if let primary, let index = rows.firstIndex(where: { $0.id == primary }) {
            // Re-loading the body resets the caret, so only do it when the editor is
            // showing a different note or the stored text actually differs — after an
            // autosave the two already match. Never overwrite pending keystrokes with
            // the old on-disk body while the save debounce or the editor is active.
            let sameNote = loadedBodyID == rows[index].id
            let bodyDiffers = committedProjection != rows[index].text
            let editingBody = window?.firstResponder === bodyView
            if !sameNote || (bodyDiffers && !hasPendingSave && !editingBody) {
                showBody(rows[index])
            } else {
                updateBodyMeta()
                updateTagChips()
            }
        } else if !composing {
            showBody(nil)
        }

        updateEmptyState()
        updateToolbarEnabled(selectedID != nil)
        persistSelection()
    }

    private func trimmedQuery() -> String {
        searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateStats(query: String) {
        let inScope = store.count(in: scope)
        let selectedCount = rows.reduce(0) { $0 + (selectedIDs.contains($1.id) ? 1 : 0) }
        if selectedCount > 1 {
            statsLabel.stringValue = "已选 \(selectedCount) 条 · 共 \(rows.count) 条"
            return
        }
        statsLabel.stringValue = query.isEmpty
            ? "\(inScope) 条 · \(rows.reduce(0) { $0 + $1.characterCount }) 字"
            : "\(rows.count) / \(inScope) 条"
    }

    /// Tag facets are the only filter left in the chip bar — the scope column owns
    /// 全部/置顶/最近删除, and a second control for the same thing drifts.
    ///
    /// Chips are added only while they FIT the column: an over-wide `NSStackView` kept
    /// its fitting width and shifted its origin left, which pushed 全部 off the pane
    /// edge (the screenshot pass caught exactly that).
    private func updateChips() {
        let query = trimmedQuery()
        let budget = max(Self.listMinimumWidth, listPane.bounds.width) - 24
        var candidates: [(kind: NoteChipKind, title: String, active: Bool)] = [
            (.all, "全部 \(store.count(in: scope))", query.isEmpty),
        ]
        for facet in Self.tagFacets(of: rows) {
            candidates.append((.tag(facet.tag, count: facet.count),
                               "#\(facet.tag) \(facet.count)",
                               query.caseInsensitiveCompare("#\(facet.tag)") == .orderedSame))
        }

        var used: CGFloat = 0
        var fitting: [(kind: NoteChipKind, title: String, active: Bool)] = []
        for candidate in candidates {
            let width = Self.chipWidth(for: candidate.title)
            guard used + width <= budget || fitting.isEmpty else { break }
            fitting.append(candidate)
            used += width + 6
        }

        let signature = "\(Int(budget / 24))|\(scopeKey())|\(query)|"
            + fitting.map { "\($0.kind):\($0.title):\($0.active)" }.joined(separator: ",")
        guard signature != chipSignature else { return }
        chipSignature = signature

        chipStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for candidate in fitting {
            let chip = NoteChipButton(kind: candidate.kind,
                                      title: candidate.title,
                                      active: candidate.active)
            chip.target = self
            chip.action = #selector(chipClicked(_:))
            chipStack.addArrangedSubview(chip)
        }
        // A bar with only 全部 in it is noise, and a hidden arranged subview would
        // still reserve the chip row's height.
        chipStack.isHidden = fitting.count <= 1
    }

    private func scopeKey() -> String {
        if case .folder(let id) = scope { return id.uuidString }
        return String(describing: scope)
    }

    /// Mirrors `NoteChipButton.intrinsicContentSize` (text + 11 pt of pill padding per
    /// side) so the fit test matches what the bar actually lays out.
    private static func chipWidth(for title: String) -> CGFloat {
        let text = NSAttributedString(string: title, attributes: [.font: Theme.caption()])
        return ceil(text.size().width) + 22 + 6
    }

    private static func tagFacets(of notes: [Note], limit: Int = 6) -> [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for note in notes {
            for tag in note.tags { counts[tag, default: 0] += 1 }
        }
        return counts.map { (tag: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                lhs.count != rhs.count ? lhs.count > rhs.count : lhs.tag < rhs.tag
            }
            .prefix(limit)
            .map { $0 }
    }

    private func updateEmptyState() {
        let show = rows.isEmpty && !composing
        emptyGroup.isHidden = !show
        bodyScroll.isHidden = show
        tagStack.isHidden = show
        formatToolbar.isHidden = show || scope.isTrash
        bodyPlaceholder.isHidden = show || bodyView.hasMarkedText() || !bodyView.string.isEmpty
        guard show else { return }
        let query = trimmedQuery()
        if scope.isTrash {
            emptyGlyph.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            emptyLabel.stringValue = "最近删除是空的\n删除的便签在这里保留 \(Note.trashRetentionDays) 天"
        } else if case .pinned = scope, query.isEmpty {
            emptyGlyph.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
            emptyLabel.stringValue = "还没有置顶便签\n选中一条便签后按 ⌘P 置顶"
        } else if case .folder = scope, !store.folders.isEmpty, query.isEmpty {
            emptyGlyph.image = NSImage(systemSymbolName: "folder.badge.plus",
                                       accessibilityDescription: nil)
            emptyLabel.stringValue = "这个文件夹还没有便签\n新建一条会自动放进来"
        } else if !query.isEmpty {
            emptyGlyph.image = NSImage(systemSymbolName: "magnifyingglass",
                                      accessibilityDescription: nil)
            emptyLabel.stringValue = "没有匹配「\(query)」的便签\n按 ⌘N 以它新建一条"
        } else {
            emptyGlyph.image = NSImage(systemSymbolName: "note.text", accessibilityDescription: nil)
            emptyLabel.stringValue = "还没有便签\n按 ⌘N 记第一条"
        }
    }

    private func selectRow(_ id: UUID?) {
        flushSave()
        guard let id, let index = rows.firstIndex(where: { $0.id == id }) else {
            selectedID = nil
            selectedIDs = []
            tableView.deselectAll(nil)
            showBody(nil)
            updateToolbarEnabled(false)
            updateStats(query: trimmedQuery())
            return
        }
        composing = false
        selectedID = id
        selectedIDs = [id]
        isReloadingList = true
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        isReloadingList = false
        refreshCellSelection()
        showBody(rows[index])
        updateToolbarEnabled(true)
        updateStats(query: trimmedQuery())
        persistSelection()
    }

    private func selectedNote() -> Note? {
        guard let id = selectedID else { return nil }
        return store.note(withID: id)
    }

    // MARK: - Body

    private func showBody(_ note: Note?) {
        beginBodyLoad()
        loadedBodyID = note?.id
        if let note, let attributed = store.body(for: note.id), attributed.length > 0,
           let storage = bodyView.textStorage {
            // The sidecar stores no display bounds (markdown has nowhere to put them), so
            // every load must re-derive them or a wide screenshot forces the column sideways.
            storage.setAttributedString(attributed)
            NoteRichText.fitAttachments(in: storage, maxWidth: bodyDisplayWidth())
            NoteRichText.fitTables(in: storage, maxWidth: bodyDisplayWidth())
            committedProjection = note.text
        } else {
            bodyView.string = note?.text ?? ""
            committedProjection = note?.text ?? ""
        }
        // A fresh body must type at the note's own body style, never inherit the
        // previous note's heading / colour typing attributes. `.textColor`, not
        // `.labelColor`: labelColor carries alpha 0.85, which `isPlain` read as a
        // custom colour and made every IME-typed plain note a 「图文」 note.
        bodyView.typingAttributes = [
            .font: NoteTypography.bodyFont(),
            .foregroundColor: NSColor.textColor,
        ]
        bodyView.selectedRange = NSRange(location: 0, length: 0)
        endBodyLoad()
        bodyView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        updateBodyMeta()
        updateTagChips()
        updateBodyPlaceholder()
        formatToolbar.refreshState()
    }

    private func beginBodyLoad() { loadingBody = true }
    private func endBodyLoad() { loadingBody = false }

    /// The width an image may occupy: the text container minus its own padding, the same
    /// inset the editor paints. A fresh window has not laid out yet, hence the fallback.
    private func bodyDisplayWidth() -> CGFloat {
        let container = bodyView.textContainer
        let padding = (container?.lineFragmentPadding ?? 5) * 2
        let candidate = bodyScroll.contentSize.width - padding
        return candidate > 120 ? candidate : 560
    }

    private func updateBodyMeta() {
        if composing {
            let count = bodyView.string.trimmingCharacters(in: .whitespacesAndNewlines).count
            metaLabel.stringValue = count == 0
                ? "新便签"
                : "新便签 · \(NoteFormat.characterCount(count)) · 自动保存"
            return
        }
        guard let note = selectedNote() else {
            metaLabel.stringValue = ""
            return
        }
        var text = "\(NoteFormat.fullDate(note.modified)) · \(NoteFormat.characterCount(note.characterCount))"
        if note.pinned { text += " · 已置顶" }
        if note.isTrashed {
            let days = max(0, Note.trashRetentionDays
                - Int((Date().timeIntervalSince(note.deletedDate ?? note.date)) / 86_400))
            metaLabel.stringValue = "最近删除 · \(days) 天后自动清理"
            return
        }
        let folder = store.folderName(for: note)
        if !folder.isEmpty { text += " · \(folder)" }
        metaLabel.stringValue = text + " · 自动保存"
    }

    /// Tags are inline `#word` inside the body (flomo's model), so the footer chips
    /// are projections — clicking one filters the list rather than editing anything.
    private func updateTagChips() {
        tagStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let tags = composing ? Note.tags(in: bodyView.string) : (selectedNote()?.tags ?? [])
        for tag in tags {
            let chip = NoteChipButton(kind: .tag(tag, count: 0), title: "#\(tag)", active: false)
            chip.target = self
            chip.action = #selector(chipClicked(_:))
            tagStack.addArrangedSubview(chip)
        }
    }

    private func updateBodyPlaceholder() {
        // An IME's marked text lives outside `string` until committed; without the
        // `hasMarkedText` check the placeholder stayed drawn underneath the pinyin /
        // wubi composition glyphs.
        bodyPlaceholder.isHidden = !emptyGroup.isHidden || bodyView.hasMarkedText()
            || !bodyView.string.isEmpty
    }

    private func updateToolbarEnabled(_ enabled: Bool) {
        copyButton.isEnabled = enabled
        pinButton.isEnabled = enabled && !scope.isTrash
        deleteButton.isEnabled = enabled && !scope.isTrash
        restoreButton.isEnabled = enabled && scope.isTrash
        purgeButton.isEnabled = enabled && scope.isTrash
        // While composing a new note no row/selectedID exists yet, but the body is
        // editable and the format buttons must still work before the first autosave
        // (the old `enabled` gate left a fresh note's toolbar dead until 0.5 s later).
        formatToolbar.setEnabled((enabled || composing) && !scope.isTrash)
    }

    // MARK: - Images

    /// One insertion path for a picked, pasted or dropped image, so the bytes always
    /// reach `NoteRichText` intact and the commit debounce always fires.
    private func insertImage(data: Data, fileExtension: String) -> Bool {
        guard !scope.isTrash else {
            CaptureToast.shared.show("最近删除不能编辑", symbol: "lock")
            return false
        }
        guard let image = NSImage(data: data) else { return false }
        _ = image
        window?.makeFirstResponder(bodyView)
        let before = bodyView.attributedString().length
        formatToolbar.insertImage(data: data, fileExtension: fileExtension)
        guard bodyView.attributedString().length > before else { return false }
        if !hasPendingSave { scheduleCommit() }
        return true
    }

    private func pickImage() {
        flushSave()
        let panel = NSOpenPanel()
        panel.title = "插入图片"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image]
        panel.message = "图片会成为便签正文的一部分（可随时调整）"
        guard panel.runModal() == .OK else { return }
        var inserted = 0
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            if insertImage(data: data, fileExtension: url.pathExtension.lowercased()) { inserted += 1 }
        }
        guard inserted == 0 else {
            CaptureToast.shared.show(inserted == 1 ? "已插入图片" : "已插入 \(inserted) 张图片",
                                     symbol: "photo")
            return
        }
        CaptureToast.shared.show("无法读取所选图片", symbol: "exclamationmark.triangle")
    }

    // MARK: - Actions

    /// ⌥N / ⌘N: an empty composer with focus in the body. No row exists until the
    /// first text commits, so an abandoned ⌥N leaves nothing behind.
    private func newNote() {
        flushSave()
        if scope.isTrash {
            scope = .all
            store.savedScope = .all
            rebuildSidebar()
            applyScopeChrome()
        }
        composing = true
        selectedID = nil
        selectedIDs = []
        searchField.stringValue = ""
        chipSignature = ""
        refreshList(selecting: nil)
        showBody(nil)
        emptyGroup.isHidden = true
        bodyScroll.isHidden = false
        bodyPlaceholder.isHidden = false
        tagStack.isHidden = false
        formatToolbar.isHidden = false
        updateToolbarEnabled(false)
        window?.makeFirstResponder(bodyView)
    }

    /// ⌥N on an empty search: carry the typed query into the new note. Searching for
    /// something that is not there usually means you wanted to write it down.
    private func newNote(carryingQuery: String) {
        newNote()
        guard !carryingQuery.isEmpty else { return }
        beginBodyLoad()
        bodyView.string = carryingQuery
        endBodyLoad()
        let length = (carryingQuery as NSString).length
        bodyView.selectedRange = NSRange(location: length, length: 0)
        updateBodyMeta()
        updateBodyPlaceholder()
        scheduleCommit()
    }

    @objc private func newNoteClicked() { newNote() }

    /// Commits the editor: creates a note, or replaces the selected note's body.
    /// A blank body never commits — clearing the editor is not a delete, and
    /// `NoteStore` refuses empties too.
    @objc private func commitAfterDelay() {
        hasPendingSave = false
        commitBody()
    }

    private func commitBody() {
        cancelScheduledCommit()
        guard !loadingBody else { return }
        let attributed = bodyView.attributedString()
        let projection = NoteRichText.plainProjection(of: attributed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if composing {
            guard !projection.isEmpty else { return }
            // Creating a note while browsing 置顶便签 must keep it visible in that
            // scope; pinning it is the least surprising way to do that.
            let pinNew = scope == .pinned
            guard let note = store.addBody(attributed, pinned: pinNew,
                                           folderID: folderIDForNewNote) else { return }
            composing = false
            selectedID = note.id
            selectedIDs = [note.id]
            loadedBodyID = note.id
            committedProjection = projection
            if pinNew { CaptureToast.shared.show("已新建并置顶", symbol: "pin.fill") }
            refreshList(selecting: note.id)
            persistSelection()
        } else if let id = selectedID {
            guard !projection.isEmpty else {
                // Apple Notes' rule: a note whose body was cleared is not a blank
                // note that resurrects its old text later — it moves to 最近删除.
                guard store.note(withID: id) != nil else { return }
                let nextID = nextRowAfter(removing: [id])
                store.trash(id)
                loadedBodyID = nil
                selectedID = nil
                selectedIDs = []
                committedProjection = ""
                afterRemoval(selecting: nextID, toast: "便签已清空，移到最近删除")
                return
            }
            committedProjection = projection
            loadedBodyID = id
            _ = store.updateBody(id, attributed: attributed)
            refreshList(selecting: id)
        } else if !scope.isTrash {
            // The editor is still editable when no row is selected (e.g. an empty
            // list or a cleared selection). Treat the first typed text as a new note
            // instead of accepting it and silently dropping it on the next debounce.
            guard !projection.isEmpty else { return }
            let pinNew = scope == .pinned
            guard let note = store.addBody(attributed, pinned: pinNew,
                                           folderID: folderIDForNewNote) else { return }
            selectedID = note.id
            selectedIDs = [note.id]
            loadedBodyID = note.id
            committedProjection = projection
            if pinNew { CaptureToast.shared.show("已新建并置顶", symbol: "pin.fill") }
            refreshList(selecting: note.id)
            persistSelection()
        }
        updateBodyMeta()
        updateTagChips()
        updateBodyPlaceholder()
    }

    /// A new note lands in the folder on screen; a smart scope creates at the root.
    private var folderIDForNewNote: UUID? {
        if case .folder(let id) = scope { return id }
        return nil
    }

    private func scheduleCommit() {
        updateBodyMeta()
        updateBodyPlaceholder()
        cancelScheduledCommit()
        hasPendingSave = true
        // `perform(_:with:afterDelay:)` runs on the main run loop and is cancellable;
        // a Timer block is not main-actor bound on this toolchain.
        perform(#selector(commitAfterDelay), with: nil, afterDelay: Self.saveDelay)
    }

    private func cancelScheduledCommit() {
        NSObject.cancelPreviousPerformRequests(withTarget: self,
                                              selector: #selector(commitAfterDelay),
                                              object: nil)
    }

    private func flushSave() {
        let hadPending = hasPendingSave
        cancelScheduledCommit()
        hasPendingSave = false
        if hadPending { commitBody() }
        else if composing, !bodyView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commitBody()
        }
    }

    private func makeListFirstResponder() {
        if window?.firstResponder !== tableView {
            window?.makeFirstResponder(tableView)
        }
    }

    /// ⏎ from the list = go read / keep writing the body.
    private func focusBody(append: Bool) {
        guard selectedID != nil || composing else {
            CaptureToast.shared.show("先选一条便签，或按 ⌘N 新建", symbol: "cursorarrow.click")
            return
        }
        if scope.isTrash {
            CaptureToast.shared.show("这条在最近删除里，先按「恢复」再编辑", symbol: "arrow.uturn.backward")
            return
        }
        let length = (bodyView.attributedString().string as NSString).length
        bodyView.selectedRange = NSRange(location: append ? length : 0, length: 0)
        window?.makeFirstResponder(bodyView)
        if !append {
            bodyView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }

    /// Rows selected for a batch action, in display order. Falls back to the primary
    /// row when the table selection set is empty (e.g. during keyboard search).
    private func selectedActionNotes() -> [Note] {
        let active: Set<UUID>
        if !selectedIDs.isEmpty {
            active = selectedIDs
        } else if let selectedID {
            active = [selectedID]
        } else {
            return []
        }
        let ordered = rows.filter { active.contains($0.id) }
        if !ordered.isEmpty { return ordered }
        if let selectedID, let note = store.note(withID: selectedID) { return [note] }
        return []
    }

    @objc private func copySelectedNote() {
        flushSave()
        let notes = selectedActionNotes()
        guard !notes.isEmpty else {
            CaptureToast.shared.show("先选一条便签", symbol: "cursorarrow.click")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // The projection, not the markup: a copy is meant to be read somewhere else.
        pasteboard.setString(notes.map(\.text).joined(separator: "\n\n"), forType: .string)
        if notes.count == 1, let note = notes.first {
            CaptureToast.shared.show("已复制全文 · \(NoteFormat.characterCount(note.characterCount))",
                                     symbol: "doc.on.doc")
        } else {
            CaptureToast.shared.show("已复制 \(notes.count) 条便签全文", symbol: "doc.on.doc")
        }
    }

    @objc private func pinSelectedNote() {
        guard !scope.isTrash else {
            CaptureToast.shared.show("最近删除里的便签不能置顶", symbol: "lock")
            return
        }
        let notes = selectedActionNotes()
        guard !notes.isEmpty else {
            CaptureToast.shared.show("先选一条便签", symbol: "cursorarrow.click")
            return
        }
        flushSave()
        // Mixed pin state pins all; a fully pinned selection unpins all. This is the
        // same toggle affordance as the single-note button, extended to a batch.
        let targetPinned = !notes.allSatisfy(\.pinned)
        let changed = store.setPinned(notes.map(\.id), pinned: targetPinned)
        guard changed > 0 else { return }
        if targetPinned {
            CaptureToast.shared.show(changed > 1 ? "已置顶 \(changed) 条便签" : "已置顶", symbol: "pin.fill")
        } else {
            CaptureToast.shared.show(changed > 1 ? "已取消置顶 \(changed) 条" : "已取消置顶", symbol: "pin")
        }
        chipSignature = ""
        rebuildSidebar()
        refreshList(selecting: selectedID)
        updateBodyMeta()
    }

    @objc private func setPinnedOnSelection(_ pinned: Bool) {
        guard !scope.isTrash else {
            CaptureToast.shared.show("最近删除里的便签不能置顶", symbol: "lock")
            return
        }
        let notes = selectedActionNotes()
        guard !notes.isEmpty else { return }
        flushSave()
        let changed = store.setPinned(notes.map(\.id), pinned: pinned)
        guard changed > 0 else { return }
        CaptureToast.shared.show(pinned
            ? (changed > 1 ? "已置顶 \(changed) 条便签" : "已置顶")
            : (changed > 1 ? "已取消置顶 \(changed) 条" : "已取消置顶"),
                                 symbol: pinned ? "pin.fill" : "pin")
        chipSignature = ""
        rebuildSidebar()
        refreshList(selecting: selectedID)
        updateBodyMeta()
    }

    /// Normal scope → the bin (recoverable for `Note.trashRetentionDays` days);
    /// nothing here deletes outright except 彻底删除 in 最近删除.
    @objc private func deleteSelectedNote() {
        flushSave()
        guard scope.isTrash else {
            trashSelectedNote()
            return
        }
        purgeSelectedNote()
    }

    private func trashSelectedNote() {
        let notes = selectedActionNotes()
        guard !notes.isEmpty else {
            CaptureToast.shared.show("先选一条便签", symbol: "cursorarrow.click")
            return
        }
        // 最近删除 is the undo bin (Apple Notes does not confirm a recoverable
        // delete); only permanent removal asks for confirmation.
        let ids = notes.map(\.id)
        let nextID = nextRowAfter(removing: ids)
        let changed = store.trash(ids)
        guard changed > 0 else { return }
        afterRemoval(selecting: nextID,
                     toast: changed > 1 ? "已移动 \(changed) 条到最近删除" : "已移到最近删除")
    }

    @objc private func restoreSelectedNote() {
        let notes = selectedActionNotes()
        guard !notes.isEmpty else {
            CaptureToast.shared.show("先选一条便签", symbol: "cursorarrow.click")
            return
        }
        let ids = notes.map(\.id)
        let changed = store.restore(ids)
        guard changed > 0 else { return }
        CaptureToast.shared.show(changed > 1 ? "已恢复 \(changed) 条便签" : "已恢复这条便签",
                                 symbol: "arrow.uturn.backward")
        chipSignature = ""
        leaveTrashIfEmpty()
        rebuildSidebar()
        // The rows left the scope being shown, so land on whatever is now on top.
        selectedID = nil
        selectedIDs = []
        refreshList(selecting: nil)
    }

    @objc private func purgeSelectedNote() {
        guard let window else { return }
        let notes = selectedActionNotes()
        guard !notes.isEmpty else {
            CaptureToast.shared.show("先选一条便签", symbol: "cursorarrow.click")
            return
        }
        let ids = notes.map(\.id)
        let nextID = nextRowAfter(removing: ids)
        let count = notes.count
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = count > 1 ? "彻底删除这 \(count) 条便签？" : "彻底删除这条便签？"
        alert.informativeText = count > 1
            ? "共 \(count) 条便签，无法撤销。"
            : "「\(notes.first?.previewText ?? "")」\n无法撤销。"
        alert.addButton(withTitle: count > 1 ? "彻底删除 \(count) 条" : "彻底删除")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.flushSave()
                self.store.remove(ids)
                self.selectedIDs = []
                self.afterRemoval(selecting: nextID,
                                  toast: count > 1 ? "已彻底删除 \(count) 条便签" : "已彻底删除")
                self.rebuildSidebar()
            }
        }
    }

    /// Next row after the block of removed rows, or the closest surviving row
    /// before it when the tail of the list was deleted.
    private func nextRowAfter(removing ids: [UUID]) -> UUID? {
        let removing = Set(ids)
        let removedIndices = rows.indices.filter { removing.contains(rows[$0].id) }
        guard let anchor = removedIndices.last else { return rows.first?.id }
        if anchor + 1 < rows.count {
            for index in (anchor + 1)..<rows.count where !removing.contains(rows[index].id) {
                return rows[index].id
            }
        }
        if anchor > 0 {
            for index in stride(from: anchor - 1, through: 0, by: -1)
                where !removing.contains(rows[index].id) {
                return rows[index].id
            }
        }
        return nil
    }

    private func nextRowAfter(_ id: UUID) -> UUID? {
        nextRowAfter(removing: [id])
    }

    private func afterRemoval(selecting nextID: UUID?, toast: String) {
        composing = false
        selectedID = nil
        selectedIDs = []
        chipSignature = ""
        leaveTrashIfEmpty()
        rebuildSidebar()
        // refreshList already selects the next row (or clears the editor when the
        // scope is now empty); calling selectRow again would reload the body twice.
        refreshList(selecting: nextID)
        CaptureToast.shared.show(toast, symbol: "trash")
    }

    /// 最近删除's sidebar row disappears once the bin is empty; staying in that
    /// scope would leave no row highlighted, so fall back to 所有便签.
    private func leaveTrashIfEmpty() {
        guard scope.isTrash, store.count(in: .trash) == 0 else { return }
        scope = .all
        store.savedScope = .all
        applyScopeChrome()
    }

    // MARK: - Folder actions

    @objc private func newFolderClicked() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "新建文件夹"
        alert.informativeText = "文件夹只分一层（便签可属于一个文件夹或留在根目录）。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "例如：工作"
        alert.accessoryView = field
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                guard let folder = self.store.addFolder(name: field.stringValue) else {
                    CaptureToast.shared.show("文件夹名不能为空", symbol: "exclamationmark.triangle")
                    return
                }
                self.scope = .folder(folder.id)
                self.store.savedScope = self.scope
                self.chipSignature = ""
                self.rebuildSidebar()
                self.applyScopeChrome()
                self.refreshList(selecting: nil)
                CaptureToast.shared.show("已新建「\(folder.name)」", symbol: "folder")
            }
        }
    }

    private func renameFolder(_ id: UUID) {
        guard let window, let folder = store.folder(withID: id) else { return }
        let alert = NSAlert()
        alert.messageText = "重命名文件夹"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = folder.name
        alert.accessoryView = field
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.store.renameFolder(id, to: field.stringValue)
                self.chipSignature = ""
                self.rebuildSidebar()
                self.refreshList(selecting: self.selectedID)
            }
        }
    }

    @objc private func moveFolderUp() { moveFolderSelected(up: true) }
    @objc private func moveFolderDown() { moveFolderSelected(up: false) }

    private func moveFolderSelected(up: Bool) {
        guard case .folder(let id) = scope else { return }
        store.moveFolder(id, up: up)
        rebuildSidebar()
    }

    private func deleteFolder(_ id: UUID) {
        guard let window, let folder = store.folder(withID: id) else { return }
        let count = store.count(in: .folder(id))
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除文件夹「\(folder.name)」？"
        alert.informativeText = count == 0
            ? "文件夹本身会被删除，便签不受影响。"
            : "里面 \(count) 条便签会回到根目录（不会被删除）。"
        alert.addButton(withTitle: "删除文件夹")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.store.deleteFolder(id)
                if case .folder(let current) = self.scope, current == id {
                    self.scope = .all
                    self.store.savedScope = .all
                }
                self.chipSignature = ""
                self.rebuildSidebar()
                self.applyScopeChrome()
                self.refreshList(selecting: nil)
                CaptureToast.shared.show(count == 0 ? "已删除文件夹" : "已删除文件夹，便签回到根目录",
                                         symbol: "folder.badge.minus")
            }
        }
    }

    private func moveSelectedNotes(to folderID: UUID?) {
        let notes = selectedActionNotes()
        guard !notes.isEmpty else { return }
        flushSave()
        let ids = notes.map(\.id)
        let moved = store.move(ids, to: folderID)
        guard moved > 0 else { return }
        let name = store.folder(withID: folderID)?.name ?? "根目录"
        CaptureToast.shared.show(moved > 1 ? "已移动 \(moved) 条到「\(name)」" : "已移到「\(name)」",
                                 symbol: "folder")
        chipSignature = ""
        rebuildSidebar()
        refreshList(selecting: selectedID)
        updateBodyMeta()
    }

    /// A note row released over the sidebar. The folder under the cursor becomes its home; the
    /// empty space below the list means 根目录 (Apple Notes' behaviour). A drop that changes nothing
    /// still counts as handled — the alternative reads as a failed drag.
    private func handleNoteDrop(row: NoteSidebarRow?, sender: NSDraggingInfo) -> Bool {
        // One pasteboard ITEM per dragged row, so the items must be walked — `string(forType:)`
        // would answer with the first one only.
        let ids = sender.draggingPasteboard.pasteboardItems?.compactMap { item in
            item.string(forType: NoteSidebarList.noteIDsType).flatMap(UUID.init(uuidString:))
        } ?? []
        guard !ids.isEmpty else { return false }
        let target: UUID?
        if let row, case .folder(let id) = row.scope { target = id } else { target = nil }
        flushSave()
        let moved = store.move(ids, to: target)
        let name = store.folder(withID: target)?.name ?? "根目录"
        CaptureToast.shared.show(moved > 1 ? "已移动 \(moved) 条到「\(name)」" : "已移到「\(name)」",
                                 symbol: "folder")
        chipSignature = ""
        rebuildSidebar()
        refreshList(selecting: selectedID)
        updateBodyMeta()
        return true
    }

    // MARK: - Menus

    @objc private func showMoreMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "新建便签", action: #selector(newNoteClicked), keyEquivalent: "")
        menu.addItem(withTitle: "复制全文", action: #selector(copySelectedNote), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "插入图片…", action: #selector(insertImageClicked), keyEquivalent: "")
        menu.addItem(withTitle: "识别剪贴板图片文字…", action: #selector(pasteImageAsText), keyEquivalent: "")
        menu.addItem(.separator())
        for format in NoteDocument.Format.allCases {
            let item = NSMenuItem(title: "导出为\(format.menuTitle)…",
                                  action: #selector(exportClicked(_:)), keyEquivalent: "")
            item.representedObject = format.rawValue
            menu.addItem(item)
        }
        menu.addItem(withTitle: "导入便签…", action: #selector(importClicked), keyEquivalent: "")
        menu.addItem(.separator())
        if store.count(in: .trash) > 0 {
            menu.addItem(withTitle: "清空最近删除…", action: #selector(emptyTrashClicked), keyEquivalent: "")
        }
        menu.addItem(withTitle: "删除未置顶便签…", action: #selector(clearUnpinned), keyEquivalent: "")
        for item in menu.items where item.action != nil { item.target = self }
        let origin = NSPoint(x: moreButton.frame.minX - 120, y: moreButton.frame.maxY + 4)
        if let host = metaLabel.superview {
            menu.popUp(positioning: nil, at: origin, in: host)
        }
    }

    /// Row menu for one folder in the sidebar.
    private func menu(for row: NoteSidebarRow) -> NSMenu? {
        guard row.isFolder, case .folder(let id) = row.scope else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "重命名…", action: #selector(renameFolderClicked(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "向上移动", action: #selector(moveFolderUp), keyEquivalent: "")
        menu.addItem(withTitle: "向下移动", action: #selector(moveFolderDown), keyEquivalent: "")
        menu.addItem(.separator())
        let remove = NSMenuItem(title: "删除文件夹…", action: #selector(deleteFolderClicked(_:)),
                                keyEquivalent: "")
        menu.addItem(remove)
        for item in menu.items {
            item.target = self
            item.representedObject = id
        }
        return menu
    }

    @objc private func renameFolderClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        renameFolder(id)
    }

    @objc private func deleteFolderClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        deleteFolder(id)
    }

    /// Row menu for the list column. Built on demand because both the target row and
    /// the folder set change under it.
    private func buildListMenu() {
        listMenu.removeAllItems()
        listMenu.autoenablesItems = false
        guard let clicked = rows[safe: tableView.clickedRow] else { return }
        // Apple Notes selects a row that was right-clicked outside the current
        // selection; clicking inside a multi-selection keeps the whole batch.
        if !selectedIDs.contains(clicked.id) {
            selectRow(clicked.id)
        }
        guard let note = rows.first(where: { $0.id == clicked.id })
            ?? store.note(withID: clicked.id) else { return }
        let targetNotes = selectedActionNotes()
        let count = max(1, targetNotes.count)
        let suffix = count > 1 ? " \(count) 条" : ""
        let copyTitle = count > 1 ? "复制 \(count) 条全文" : "复制全文"
        if scope.isTrash || note.isTrashed {
            // 最近删除 is read-only: pinning or filing a trashed note makes no sense.
            listMenu.addItem(withTitle: "恢复\(suffix)", action: #selector(restoreClicked(_:)), keyEquivalent: "")
            listMenu.addItem(withTitle: "彻底删除\(suffix)", action: #selector(purgeClicked(_:)), keyEquivalent: "")
            listMenu.addItem(.separator())
            listMenu.addItem(withTitle: copyTitle, action: #selector(copyClicked(_:)), keyEquivalent: "")
            for item in listMenu.items where item.action != nil { item.target = self }
            return
        }
        let allPinned = !targetNotes.isEmpty && targetNotes.allSatisfy(\.pinned)
        let pinTitle = allPinned
            ? (count > 1 ? "取消置顶 \(count) 条" : "取消置顶")
            : (count > 1 ? "置顶 \(count) 条" : "置顶")
        let pinned = NSMenuItem(title: pinTitle,
                                action: allPinned ? #selector(unpinClicked(_:)) : #selector(pinClicked(_:)),
                                keyEquivalent: "")
        listMenu.addItem(pinned)
        listMenu.addItem(.separator())
        let move = NSMenuItem(title: count > 1 ? "移动 \(count) 条到文件夹" : "移到文件夹",
                              action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let root = NSMenuItem(title: "根目录", action: #selector(moveNoteClicked(_:)), keyEquivalent: "")
        root.representedObject = NSNull()
        root.target = self
        submenu.addItem(root)
        for folder in store.folders {
            let item = NSMenuItem(title: folder.name, action: #selector(moveNoteClicked(_:)),
                                  keyEquivalent: "")
            item.representedObject = folder.id
            item.target = self
            item.state = count == 1 && note.folderID == folder.id ? .on : .off
            submenu.addItem(item)
        }
        move.submenu = submenu
        listMenu.addItem(move)
        listMenu.addItem(withTitle: copyTitle, action: #selector(copyClicked(_:)), keyEquivalent: "")
        listMenu.addItem(.separator())
        listMenu.addItem(withTitle: "删除\(suffix)", action: #selector(trashClicked(_:)), keyEquivalent: "")
        for item in listMenu.items where item.action != nil { item.target = self }
    }

    @objc private func pinClicked(_ sender: NSMenuItem) { setPinnedOnSelection(true) }
    @objc private func unpinClicked(_ sender: NSMenuItem) { setPinnedOnSelection(false) }
    @objc private func trashClicked(_ sender: NSMenuItem) {
        flushSave()
        trashSelectedNote()
    }
    @objc private func restoreClicked(_ sender: NSMenuItem) { restoreSelectedNote() }
    @objc private func purgeClicked(_ sender: NSMenuItem) { purgeSelectedNote() }
    @objc private func copyClicked(_ sender: NSMenuItem) { copySelectedNote() }
    @objc private func moveNoteClicked(_ sender: NSMenuItem) {
        moveSelectedNotes(to: sender.representedFolderID)
    }

    @objc private func chipClicked(_ sender: NoteChipButton) {
        switch sender.kind {
        case .all:
            searchField.stringValue = ""
        case .pinned:
            scope = .pinned
            store.savedScope = .pinned
            chipSignature = ""
            rebuildSidebar()
            applyScopeChrome()
        case .tag(let tag, _):
            let wanted = "#" + tag
            searchField.stringValue =
                searchField.stringValue.caseInsensitiveCompare(wanted) == .orderedSame ? "" : wanted
        }
        chipSignature = ""
        refreshList(selecting: selectedID)
    }

    // MARK: - Import / export

    /// One FILE PER NOTE into a folder the user picks, so the result is something they
    /// can keep in iCloud, commit to a repo, or re-import into JJType later.
    @objc private func exportClicked(_ sender: NSMenuItem) {
        flushSave()
        let raw = (sender.representedObject as? String) ?? NoteDocument.Format.markdown.rawValue
        let format = NoteDocument.Format(rawValue: raw) ?? .markdown
        // Exporting what is on screen: a folder scope exports that folder, 最近删除
        // exports nothing (those rows are already doomed).
        let subset: [Note]?
        switch scope {
        case .all: subset = nil
        case .trash: subset = store.notes(in: .trash)
        default: subset = store.notes(in: scope)
        }
        let rowsToWrite = subset ?? store.displayNotes
        guard !rowsToWrite.isEmpty else {
            CaptureToast.shared.show("这个范围里没有便签可导出", symbol: "doc.text")
            return
        }
        let panel = NSOpenPanel()
        panel.title = "导出便签"
        panel.message = "把 \(rowsToWrite.count) 条便签导出为\(format.menuTitle)，每条一个文件（可新建文件夹）"
        panel.prompt = "导出到此文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory,
                                                      in: .userDomainMask).first
        panel.nameFieldStringValue = NoteStore.suggestedExportName()
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let store = self.store
        let subsetForRun = subset
        Task { @MainActor in
            do {
                let count = try await store.export(to: directory, format: format, subset: subsetForRun)
                CaptureToast.shared.show("已导出 \(count) 条到 \(directory.lastPathComponent)",
                                         symbol: "arrow.down.doc", duration: 8)
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            } catch {
                CaptureToast.shared.show((error as? LocalizedError)?.errorDescription ?? "导出失败",
                                         symbol: "exclamationmark.triangle")
            }
        }
    }

    @objc private func importClicked() {
        flushSave()
        let panel = NSOpenPanel()
        panel.title = "导入便签"
        panel.message = "选择 .md / .txt / .html / .rtf / .rtfd 文件，或包含它们的文件夹"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        let store = self.store
        Task { @MainActor [weak self] in
            do {
                let report = try await store.importNotes(from: urls)
                self?.handleImportSuccess(report)
            } catch {
                CaptureToast.shared.show((error as? LocalizedError)?.errorDescription ?? "导入失败",
                                         symbol: "exclamationmark.triangle")
            }
        }
    }

    private func handleImportSuccess(_ report: NoteImportReport) {
        chipSignature = ""
        searchField.stringValue = ""
        scope = .all
        store.savedScope = .all
        composing = false
        selectedID = nil
        selectedIDs = []
        rebuildSidebar()
        applyScopeChrome()
        refreshList(selecting: nil)
        guard let window else {
            CaptureToast.shared.show(report.summary, symbol: "arrow.up.doc")
            return
        }
        let alert = NSAlert()
        alert.messageText = "导入完成"
        alert.informativeText = report.summary
            + (report.failures.isEmpty ? "" : "\n未能读取：\(report.failures.joined(separator: "、"))")
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window) { _ in }
    }

    @objc private func insertImageClicked() { pickImage() }

    @objc private func emptyTrashClicked() {
        let count = store.count(in: .trash)
        guard count > 0, let window else {
            CaptureToast.shared.show("最近删除已经是空的", symbol: "trash")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "清空最近删除？"
        alert.informativeText = "将永久删除 \(count) 条便签，无法撤销。"
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.composing = false
                self.selectedID = nil
                self.selectedIDs = []
                self.store.emptyTrash()
                self.chipSignature = ""
                self.leaveTrashIfEmpty()
                self.rebuildSidebar()
                self.refreshList(selecting: nil)
                CaptureToast.shared.show("已清空 \(count) 条便签", symbol: "trash")
            }
        }
    }

    @objc private func clearUnpinned() {
        let count = store.notes.filter { !$0.pinned && !$0.isTrashed }.count
        guard count > 0 else {
            CaptureToast.shared.show("没有未置顶的便签可清空", symbol: "trash")
            return
        }
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "把全部未置顶便签移到最近删除？"
        alert.informativeText = "共 \(count) 条（已置顶的不动）。会先移到「最近删除」，\(Note.trashRetentionDays) 天后彻底清除。"
        alert.addButton(withTitle: "移到最近删除")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard response == .alertFirstButtonReturn, let self else { return }
                self.composing = false
                self.selectedID = nil
                self.selectedIDs = []
                self.chipSignature = ""
                self.store.clearUnpinned()
                self.rebuildSidebar()
                self.refreshList(selecting: nil)
                self.showBody(nil)
                CaptureToast.shared.show("已移除 \(count) 条便签", symbol: "trash")
            }
        }
    }

    /// Notes are plain text so ⌘V pastes normally; an image has no sensible text form,
    /// which is what this command supplies.
    @objc private func pasteImageAsText() {
        flushSave()
        guard !scope.isTrash else {
            CaptureToast.shared.show("最近删除不能编辑", symbol: "lock")
            return
        }
        guard let payload = NotePasteboard.imageData(NSPasteboard.general) else {
            CaptureToast.shared.show("剪贴板里没有图片", symbol: "photo")
            return
        }
        if selectedID == nil && !composing { newNote() }
        CaptureToast.shared.show("正在识别图片文字…", symbol: "text.viewfinder", duration: 20)
        ocrGeneration += 1
        let generation = ocrGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let recognized: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                guard let source = NSImage(data: payload),
                      let cgImage = source.cgImage(forProposedRect: nil, context: nil,
                                                   hints: nil) else {
                    return .failure(NotePasteboardError.decodeFailed)
                }
                do {
                    return .success(try TextRecognizer.recognize(cgImage).text)
                } catch {
                    return .failure(error)
                }
            }.value
            guard generation == self.ocrGeneration else { return }
            guard self.isOnScreen else {
                CaptureToast.shared.hide()
                return
            }
            switch recognized {
            case .success(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    CaptureToast.shared.show("图片里没有可保存的文字", symbol: "exclamationmark.triangle")
                    return
                }
                self.insertAtCaret(trimmed)
                CaptureToast.shared.show("已识别 \(trimmed.count) 个字符", symbol: "text.viewfinder")
            case .failure(let error):
                CaptureToast.shared.show((error as? LocalizedError)?.errorDescription ?? "识别图片文字失败",
                                         symbol: "exclamationmark.triangle")
            }
        }
    }

    private func insertAtCaret(_ text: String) {
        window?.makeFirstResponder(bodyView)
        let range = bodyView.selectedRange()
        bodyView.insertText(text, replacementRange: range)
        bodyView.didChangeText()
        scheduleCommit()
    }

    // MARK: - Split widths

    private func restoreSplitWidths() {
        let folder = UserDefaults.standard.double(forKey: Self.folderWidthKey)
        if folder > Self.folderMinimumWidth, folder < Self.folderMaximumWidth {
            pendingFolderPosition = folder
        }
        let list = UserDefaults.standard.double(forKey: Self.listWidthKey)
        if list > Self.listMinimumWidth, list < Self.listMaximumWidth {
            pendingListPosition = list
        }
    }

    private var pendingFolderPosition: CGFloat?
    private var pendingListPosition: CGFloat?

    private func applyPendingDividers() {
        // The second divider's position is measured from the split view's leading edge,
        // so the folder column has to be placed first for the list width to mean the
        // list width.
        if let folder = pendingFolderPosition {
            pendingFolderPosition = nil
            split.setPosition(folder, ofDividerAt: 0)
        }
        if let list = pendingListPosition {
            pendingListPosition = nil
            let folder = split.subviews.first?.frame.width ?? Self.folderWidth
            split.setPosition(folder + list, ofDividerAt: 1)
        }
    }

    // MARK: - Selection persistence

    private func persistSelection() {
        let value = selectedID?.uuidString ?? ""
        if UserDefaults.standard.string(forKey: Self.selectedIDKey) != value {
            UserDefaults.standard.set(value, forKey: Self.selectedIDKey)
        }
    }

    // MARK: - Store observation

    private func handleStoreChange() {
        guard isOnScreen else { return }
        // An autosave round-trip lands here; the editor must not be re-loaded while
        // the user is typing in it or the caret jumps.
        let typingHere = window?.firstResponder === bodyView
        if !typingHere, !composing, let note = selectedNote(), committedProjection != note.text {
            showBody(note)
        }
        rebuildSidebar()
        refreshList(selecting: selectedID)
    }

    // MARK: - Keys

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let unmodified = mods.isEmpty || mods == [.shift]
        let typingInBody = window?.firstResponder === bodyView

        switch event.keyCode {
        case 36, 76: // Return / keypad Enter
            // In the editor ⏎ is a newline; in the list it opens the body; on an
            // empty search it writes the query into a new note. ⌘⏎/⌥⏎ stay untouched.
            guard unmodified, !typingInBody else { return false }
            if window?.firstResponder === searchField, rows.isEmpty, !trimmedQuery().isEmpty {
                newNote(carryingQuery: trimmedQuery())
                return true
            }
            focusBody(append: true)
            return true
        case 51 where mods == [.command]: // ⌘⌫
            if scope.isTrash { purgeSelectedNote() } else { deleteSelectedNote() }
            return true
        case 51 where mods == [.command, .shift]: // ⇧⌘⌫
            emptyTrashClicked()
            return true
        case 51 where mods.isEmpty: // ⌫ while the note list owns focus
            guard window?.firstResponder === tableView else { return false }
            if scope.isTrash { purgeSelectedNote() } else { deleteSelectedNote() }
            return true
        case 53: // Escape
            // An IME composition owns Escape: it cancels the marked text, and closing
            // the window there would throw away the whole note being typed.
            if typingInBody, bodyView.hasMarkedText() { return false }
            if window?.firstResponder === tableView, selectedIDs.count > 1, let selectedID {
                selectRow(selectedID)
                return true
            }
            if window?.firstResponder === searchField, !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                chipSignature = ""
                refreshList(selecting: selectedID)
                return true
            }
            if typingInBody, !composing {
                window?.makeFirstResponder(tableView)
                return true
            }
            if composing, bodyView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                closeAndRelease()
                return true
            }
            return false
        default:
            break
        }

        guard mods == [.command] || mods == [.command, .option] || mods == [.command, .shift] else {
            return false
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (key, mods) {
        case ("n", [.command]):
            newNote()
            return true
        case ("f", [.command]):
            window?.makeFirstResponder(searchField)
            searchField.selectText(nil)
            return true
        case ("a", [.command]):
            // ⌘A selects every row in the list. Only the body and the search field
            // keep their own select-all; `currentEditor()` identifies the field editor
            // because a focused NSSearchField is actually represented by an NSTextView.
            if typingInBody || searchField.currentEditor() != nil {
                return false
            }
            makeListFirstResponder()
            tableView.selectAll(nil)
            return true
        case ("p", [.command]):
            pinSelectedNote()
            return true
        case ("c", [.command, .shift]):
            copySelectedNote()
            return true
        case ("v", [.command, .option]):
            pasteImageAsText()
            return true
        case ("e", [.command, .shift]):
            exportClicked(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
            return true
        case ("i", [.command, .shift]):
            importClicked()
            return true
        default:
            break
        }
        // Formatting shortcuts only mean something while typing in the body.
        guard typingInBody, !scope.isTrash else { return false }
        switch (key, mods) {
        case ("b", [.command]): formatToolbar.toggleBold(); return true
        case ("i", [.command]): formatToolbar.toggleItalic(); return true
        case ("u", [.command]): formatToolbar.toggleUnderline(); return true
        case ("x", [.command, .shift]): formatToolbar.toggleStrike(); return true
        case ("k", [.command]): formatToolbar.linkClicked(); return true
        case ("l", [.command, .shift]): formatToolbar.toggleBullet(); return true
        case ("l", [.command, .option]): formatToolbar.toggleNumbered(); return true
        case ("0", [.command]): formatToolbar.applyHeading(nil); return true
        case ("1", [.command]): formatToolbar.applyHeading(1); return true
        case ("2", [.command]): formatToolbar.applyHeading(2); return true
        case ("3", [.command]): formatToolbar.applyHeading(3); return true
        default: return false
        }
    }

    // MARK: - Geometry

    private static func clampToVisibleScreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        var frame = window.frame
        // Never shrink below what the window itself requires — `minSize` already guards
        // the ratio; scaling here by a factor of the visible frame used to violate the
        // window's own minimum — a 0.92 factor once squeezed the whole window
        // under `minSize` on a short display.
        frame.size.width = Swift.max(window.minSize.width,
                                     Swift.min(frame.width, visible.width))
        frame.size.height = Swift.max(window.minSize.height,
                                      Swift.min(frame.height, visible.height))
        frame.origin.x = Swift.max(visible.minX + 16,
                                  Swift.min(frame.minX, visible.maxX - frame.width - 16))
        frame.origin.y = Swift.max(visible.minY + 16,
                                  Swift.min(frame.minY, visible.maxY - frame.height - 16))
        window.setFrame(frame, display: false)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        flushSave()
        persistSelection()
        removeKeyMonitor()
        formatToolbar.shutdown()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        applyPendingDividers()
    }

    func windowDidResize(_ notification: Notification) {
        refitImagesInBody()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Tabbing out to copy something from another app must never cost a keystroke.
        flushSave()
    }
}

// MARK: - Text / table / menu delegates

extension NoteWindowController: NSSearchFieldDelegate, NSTextFieldDelegate,
                               NSTextViewDelegate, NSMenuDelegate,
                               NSTableViewDataSource, NSTableViewDelegate {
    func controlTextDidChange(_ obj: Notification) {
        chipSignature = ""
        refreshList(selecting: selectedID)
    }

    func textDidChange(_ notification: Notification) {
        guard !loadingBody else { return }
        scheduleCommit()
        updateTagChips()
    }

    /// Inside a table, ⏎/Tab move to the next cell, Backspace at a cell's start moves
    /// to the previous cell, and ⏎/Tab in the LAST cell append a row (Apple Notes'
    /// behaviour). A raw newline inside a cell would break the positional cell mapping
    /// used by the markdown writer, so it is never allowed.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let storage = textView.textStorage, storage.length > 0 else { return false }
        let caret = textView.selectedRange()

        let probe = min(max(caret.location, 0), storage.length - 1)
        if let cell = NoteRichText.tableCell(at: probe, in: storage) {
            let isInsertCommand = commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertTab(_:))
            let isBacktab = commandSelector == #selector(NSResponder.insertBacktab(_:))
            let isBackspace = commandSelector == #selector(NSResponder.deleteBackward(_:))

            if caret.length > 0 {
                let insideOneCell = NSLocationInRange(caret.location, cell.range)
                    && NSMaxRange(caret) <= NSMaxRange(cell.range)
                if isInsertCommand, insideOneCell {
                    textView.insertText("", replacementRange: caret)
                    return true
                }
                if isInsertCommand || isBacktab || isBackspace {
                    // Never let a cross-cell edit insert/delete paragraph separators.
                    return true
                }
                return false
            }

            let cells = NoteRichText.tableCellDescriptors(in: storage).filter { $0.table === cell.table }
            guard let index = cells.firstIndex(where: {
                $0.range.location == cell.range.location && $0.row == cell.row && $0.column == cell.column
            }) else { return false }

            if isBacktab {
                if let previous = cells[safe: index - 1] {
                    textView.setSelectedRange(NoteRichText.tableCaret(in: previous))
                }
                return true
            }
            if isInsertCommand {
                if let next = cells[safe: index + 1] {
                    textView.setSelectedRange(NoteRichText.tableCaret(in: next))
                    return true
                }
                // Last cell: append a row and move the caret into its first cell.
                guard textView.shouldChangeText(in: cell.range, replacementString: "") else { return true }
                if let newCaret = NoteRichText.insertRow(in: storage, at: cell.row + 1,
                                                          table: cell.table, template: cell) {
                    textView.setSelectedRange(newCaret)
                    textView.didChangeText()
                    formatToolbar.refreshState()
                }
                return true
            }
            if isBackspace, caret.location <= cell.range.location {
                guard let previous = cells[safe: index - 1] else { return false }
                textView.setSelectedRange(NoteRichText.tableCaret(in: previous))
                return true
            }
            return false
        }

        // Apple Notes' checklist continuation: ⏎ at the end of a to-do line starts the
        // next item with an empty ☐ marker instead of dropping back to plain text.
        if commandSelector == #selector(NSResponder.insertNewline(_:)), caret.length == 0 {
            let owner = storage.string as NSString
            let anchor = min(max(caret.location, 0), owner.length - 1)
            let paragraph = owner.paragraphRange(for: NSRange(location: anchor, length: 0))
            let raw = owner.substring(with: paragraph)
            let line = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
            guard NoteRichText.isTodoLine(line) else { return false }
            let head = line.drop(while: { $0 == " " || $0 == "\t" })
            let trimmed = head.dropFirst(NoteTypography.todoOpen.count)
                .trimmingCharacters(in: .whitespaces)
            // A bare marker means "leave the checklist": let the default newline land.
            guard !trimmed.isEmpty else { return false }
            textView.insertText("\n" + NoteTypography.todoOpen, replacementRange: caret)
            return true
        }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count, rows[row].hasExcerpt else { return Self.shortRowHeight }
        return Self.rowHeight
    }

    /// Drag source for Apple Notes' drag-onto-folder gesture. Our own pasteboard type only: a drag
    /// must never rewrite what the user actually copied.
    func tableView(_ tableView: NSTableView,
                   pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let id = rows[safe: row]?.id.uuidString else { return nil }
        flushSave()
        return NoteDragPayload(id: id)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        let cell = NoteRowCell.dequeue(from: tableView)
        guard row < rows.count else { return cell }
        let selectedRows = tableView.selectedRowIndexes
        cell.configure(note: rows[row],
                       selected: selectedRows.contains(row),
                       folderName: scope.isTrash ? "" : store.folderName(for: rows[row]))
        return cell
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        // Moving the caret between a heading and body text must repaint the format
        // bar's toggles, exactly like Apple Notes does.
        guard !loadingBody else { return }
        formatToolbar.refreshState()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let selectedRows = tableView.selectedRowIndexes
        let newSelection = Set(selectedRows.compactMap { rows[safe: $0]?.id })
        refreshCellSelection()
        // A refresh already loads the body deliberately; acting here too would
        // flush an autosave into the note the user is still typing in.
        guard !isReloadingList else { return }
        selectedIDs = newSelection
        // Clicking a row should hand keyboard focus to the list so ↑↓ and ⌘A apply
        // to notes, not to the body text that happened to be focused before. A
        // programmatic refresh returned above and never steals focus from the editor.
        if tableView.clickedRow >= 0, window?.firstResponder !== tableView {
            makeListFirstResponder()
        }

        if newSelection.isEmpty {
            flushSave()
            composing = false
            selectedID = nil
            loadedBodyID = nil
            committedProjection = ""
            showBody(nil)
            updateToolbarEnabled(false)
            updateStats(query: trimmedQuery())
            persistSelection()
            return
        }

        // The clicked row is the new primary when it is selected; keyboard and
        // programmatic changes fall back to the previous primary or the first row.
        let clickedID = tableView.clickedRow >= 0
            ? rows[safe: tableView.clickedRow]?.id : nil
        let primaryID = clickedID.flatMap { newSelection.contains($0) ? $0 : nil }
            ?? selectedID.flatMap { newSelection.contains($0) ? $0 : nil }
            ?? rows.first(where: { newSelection.contains($0.id) })?.id
        guard let primaryID else { return }

        if primaryID == selectedID {
            // Only the selected set changed (e.g. ⇧/⌘ extension); body stays put.
            updateStats(query: trimmedQuery())
            persistSelection()
            return
        }

        flushSave()
        guard let note = store.note(withID: primaryID) else { return }
        composing = false
        selectedID = primaryID
        // flushSave can commit a brand-new note and re-sort; reapply the user's
        // selected ids after the refresh so the batch selection is not lost.
        let visibleIDs = Set(rows.map(\.id))
        var wanted = newSelection.intersection(visibleIDs)
        if visibleIDs.contains(primaryID) { wanted.insert(primaryID) }
        if wanted.isEmpty { wanted = [primaryID] }
        selectedIDs = wanted
        let indices = IndexSet(rows.indices.filter { wanted.contains(rows[$0].id) })
        if !indices.isEmpty {
            isReloadingList = true
            tableView.selectRowIndexes(indices, byExtendingSelection: false)
            isReloadingList = false
        }
        refreshCellSelection()
        showBody(note)
        updateToolbarEnabled(true)
        updateStats(query: trimmedQuery())
        persistSelection()
    }

    /// `selectionHighlightStyle = .none` means AppKit paints nothing on a selection
    /// change, and it does NOT hand the cells back through `viewFor` — so the rows must
    /// be told explicitly, or the accent card stays on the previously selected row.
    private func refreshCellSelection() {
        let selected = tableView.selectedRowIndexes
        // Bounded by the TABLE's count, not `rows.count`: an out-of-range row is an
        // AppKit exception rather than a nil return.
        for row in 0..<min(rows.count, tableView.numberOfRows) {
            guard let cell = tableView.view(atColumn: 0, row: row,
                                            makeIfNecessary: false) as? NoteRowCell else { continue }
            cell.apply(selected: selected.contains(row))
        }
    }

    @objc private func rowDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count else { return }
        selectRow(rows[row].id)
        focusBody(append: true)
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === listMenu else { return }
        buildListMenu()
    }
}

// MARK: - NSSplitViewDelegate

extension NoteWindowController: NSSplitViewDelegate {
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        // Only the body column absorbs a window resize; the two navigation columns keep
        // their widths, which is what Apple Notes does.
        view === bodyPane
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMin: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        dividerIndex == 0
            ? Self.folderMinimumWidth
            : currentFolderWidth + Self.listMinimumWidth
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMax: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        switch dividerIndex {
        case 0: return Swift.min(Self.folderMaximumWidth, splitView.bounds.width - 560)
        default:
            return Swift.min(currentFolderWidth + Self.listMaximumWidth,
                             splitView.bounds.width - 420)
        }
    }

    private var currentFolderWidth: CGFloat {
        let width = split.subviews.first?.frame.width ?? Self.folderWidth
        return width > 1 ? width : Self.folderWidth
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        applyPendingDividers()
        let folder = split.subviews.first?.frame.width ?? 0
        let list = split.subviews[safe: 1]?.frame.width ?? 0
        if folder > Self.folderMinimumWidth - 1 {
            let stored = UserDefaults.standard.double(forKey: Self.folderWidthKey)
            if abs(stored - folder) > 1 { UserDefaults.standard.set(folder, forKey: Self.folderWidthKey) }
        }
        if list > Self.listMinimumWidth - 1 {
            // The chip bar fits the column it lives in, so a divider drag re-fits it.
            updateChips()
            let stored = UserDefaults.standard.double(forKey: Self.listWidthKey)
            if abs(stored - list) > 1 { UserDefaults.standard.set(list, forKey: Self.listWidthKey) }
        }
        refitImagesInBody()
    }

    /// Re-derives every image's display rectangle after a column change. Deliberately
    /// NOT routed through the commit debounce: a resize is a layout fact, not an edit,
    /// and the next real change saves the current bounds anyway.
    private func refitImagesInBody() {
        guard let storage = bodyView.textStorage, storage.length > 0 else { return }
        let hasImages = NoteRichText.countAttachments(storage) > 0
        let hasTables = NoteRichText.containsTable(storage)
        guard hasImages || hasTables else { return }
        if hasImages {
            NoteRichText.fitAttachments(in: storage, maxWidth: bodyDisplayWidth())
        }
        if hasTables {
            NoteRichText.fitTables(in: storage, maxWidth: bodyDisplayWidth())
        }
        bodyView.needsDisplay = true
    }
}

/// One dragged note. Only our own type is offered so a drag leaves the user's real clipboard alone.
private final class NoteDragPayload: NSObject, NSPasteboardWriting {
    private let id: String

    init(id: String) { self.id = id }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [NoteSidebarList.noteIDsType]
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == NoteSidebarList.noteIDsType ? id : nil
    }
}

// MARK: - Folder sidebar

/// A flipped container that lays its rows out by frame. Auto Layout inside a scroll
/// view's document view fights the width AppKit assigns, and the sidebar is a fixed
/// 28 pt grid anyway.
private final class NoteSidebarList: NSView {
    /// Payload of a note dragged out of the list column (Apple Notes' drag-to-folder).
    static let noteIDsType = NSPasteboard.PasteboardType("com.aigens.jjtype.note-ids")

    var onSelect: ((NoteSidebarRow) -> Void)?
    var onMenu: ((NoteSidebarRow) -> NSMenu?)?
    /// A drop landed. Argument is the folder row under the cursor, or nil for the empty
    /// space below the list (= 根目录). Returning false rejects the drop.
    var onDrop: ((NoteSidebarRow?, NSDraggingInfo) -> Bool)?

    private var rows: [NoteSidebarRow] = []
    private var hoveredRow: NoteSidebarRow?
    private var dropTarget: NoteSidebarRow?
    private var tracking: NSTrackingArea?
    private var keyStateObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // The document view must KEEP its autoresizing mask. With
        // `translatesAutoresizingMaskIntoConstraints = false` and no constraints, Auto Layout leaves
        // it 0 pt wide — and a zero-width document view still DRAWS (drawing is clipped by the clip
        // view, not by the document view's bounds) while `hitTest` short-circuits on those same
        // empty bounds, so every row renders and none of them receives a click.
        autoresizingMask = [.width]
        registerForDraggedTypes([Self.noteIDsType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    deinit {
        keyStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func setRows(_ newRows: [NoteSidebarRow]) {
        subviews.forEach { $0.removeFromSuperview() }
        rows = newRows
        hoveredRow = nil
        dropTarget = nil
        for row in newRows { addSubview(row) }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // NSClipView stretches a document view with `.width` by the width DELTA of the
        // clip view, so a starting frame wider than the clip doubled the list (190 -> 374
        // in a 184 pt column) and pushed every row's right-hand count outside the clip.
        // Snap the width to the clip on every pass; later resizes keep it in sync.
        let clipWidth = enclosingScrollView?.contentSize.width ?? bounds.width
        if clipWidth > 0, abs(bounds.width - clipWidth) > 0.5 {
            super.setFrameSize(NSSize(width: clipWidth, height: bounds.height))
            updateTrackingAreas()
        }
        var y: CGFloat = 4
        for row in rows {
            row.frame = NSRect(x: 4, y: y, width: max(bounds.width - 8, 40),
                               height: row.fittingHeight)
            y += row.fittingHeight + row.bottomGap
        }
        let wanted = NSSize(width: bounds.width, height: max(y + 4, bounds.height))
        if abs(wanted.height - bounds.height) > 0.5 { super.setFrameSize(wanted) }
    }

    /// A folder-column drag changes the width without touching the rows, and the row width plus the
    /// right-aligned count both follow it, so the fixed grid has to be re-divided. The height we set
    /// ourselves never changes here, which keeps `layout` → `setFrameSize` from recursing.
    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - bounds.width) > 0.5
        super.setFrameSize(newSize)
        guard widthChanged else { return }
        needsLayout = true
        updateTrackingAreas()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        keyStateObservers.removeAll()
        guard let window else { return }
        // The selected row is solid accent only while the window is key; Apple grey fill takes over
        // the moment focus leaves, and nothing else tells these hand-drawn rows about it.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyStateObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in self?.rows.forEach { $0.needsDisplay = true }
                }
            )
        }
    }

    private func row(at event: NSEvent) -> NoteSidebarRow? {
        let point = convert(event.locationInWindow, from: nil)
        return rows.first(where: { $0.frame.contains(point) })
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let hit = row(at: event), !hit.isSectionHeader else { return }
        // A single click always selects. Double-click used to open the rename alert on
        // a folder, which made an ordinary double-click pop a modal dialog; renaming
        // lives in the row's context menu (and the folder header is a click target,
        // not an editor).
        onSelect?(hit)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let hit = row(at: event), let menu = onMenu?(hit) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: hit)
    }

    // MARK: - Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        let hit = row(at: event)
        setHovered(hit?.isSectionHeader == true ? nil : hit)
    }

    override func mouseExited(with event: NSEvent) { setHovered(nil) }

    private func setHovered(_ row: NoteSidebarRow?) {
        guard row !== hoveredRow else { return }
        hoveredRow?.hovered = false
        hoveredRow = row
        row?.hovered = true
    }

    // MARK: - Drop target

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        noteDragOperation(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        noteDragOperation(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { showDropTarget(nil) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !noteDragOperation(sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let target = dropTargetRow(sender)
        showDropTarget(nil)
        guard !noteDragOperation(sender).isEmpty else { return false }
        return onDrop?(target, sender) ?? false
    }

    private func noteDragOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.move),
              sender.draggingPasteboard.data(forType: Self.noteIDsType) != nil else {
            showDropTarget(nil)
            return []
        }
        let target = dropTargetRow(sender)
        showDropTarget(target)
        return .move
    }

    /// The folder under the cursor. Empty space below the list means 根目录, so the caller still
    /// accepts the drop — with no row, nothing gets highlighted.
    private func dropTargetRow(_ sender: NSDraggingInfo) -> NoteSidebarRow? {
        let point = convert(sender.draggingLocation, from: nil)
        guard let hit = rows.first(where: { $0.frame.contains(point) }),
              hit.isFolder, !hit.isSectionHeader else { return nil }
        return hit
    }

    private func showDropTarget(_ row: NoteSidebarRow?) {
        guard row !== dropTarget else { return }
        dropTarget?.dropHighlighted = false
        dropTarget = row
        row?.dropHighlighted = true
    }
}

/// One sidebar entry: symbol, name, trailing count, hand-painted selection.
private final class NoteSidebarRow: NSView {
    let scope: NoteScope
    let isFolder: Bool
    var fittingHeight: CGFloat { fittingHeightValue ?? 28 }
    var bottomGap: CGFloat { bottomGapValue ?? 2 }
    private let symbol: String
    private let title: String
    private let count: Int
    private var selected: Bool
    var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    var dropHighlighted = false { didSet { if dropHighlighted != oldValue { needsDisplay = true } } }

    init(scope: NoteScope, title: String, symbol: String, count: Int, selected: Bool) {
        self.scope = scope
        self.title = title
        self.symbol = symbol
        self.count = count
        self.selected = selected
        self.isFolder = scope != .all && scope != .pinned && scope != .trash
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        wantsLayer = true
    }

    /// A section label — the same view type so the container's frame math stays one loop.
    static func sectionHeader(_ text: String) -> NoteSidebarRow {
        let header = NoteSidebarRow(scope: .all, title: text, symbol: "", count: -1, selected: false)
        header.isHeader = true
        header.isSectionHeader = true
        header.fittingHeightValue = 22
        header.bottomGapValue = 4
        return header
    }

    private(set) var isSectionHeader = false
    private var isHeader = false
    private var fittingHeightValue: CGFloat?
    private var bottomGapValue: CGFloat?

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 28) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Rows are painted by `NoteSidebarList` and never handle events themselves: letting
    /// AppKit hit-test the row view meant the click had to bubble up the responder chain,
    /// where an unhandled row could swallow it. Returning nil from hitTest routes every
    /// click straight to the list's mouseDown.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        // Apple Notes' sidebar states: solid accent fill with white content while the window is key,
        // a neutral grey fill for a selected row in an inactive window, a faint wash under the
        // cursor, and a dashed ring while a note is being dragged over the folder.
        let keySelected = selected && (window?.isKeyWindow ?? false)
        if !isHeader && (selected || hovered || dropHighlighted) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 2), xRadius: 6, yRadius: 6)
            if dropHighlighted {
                Theme.accent.withAlphaComponent(0.2).setFill()
                path.fill()
                Theme.accent.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            } else if keySelected {
                Theme.accent.setFill()
                path.fill()
            } else if selected {
                NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
                path.fill()
            } else {
                NSColor.quaternaryLabelColor.setFill()
                path.fill()
            }
        }
        let contentColor: NSColor = isHeader ? .tertiaryLabelColor
            : (keySelected ? .white : (selected ? .labelColor : .secondaryLabelColor))
        let left: CGFloat = isHeader ? 8 : 10
        if !symbol.isEmpty,
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let configuration = NSImage.SymbolConfiguration(pointSize: isHeader ? 10 : 12,
                                                            weight: .regular)
            let configured = image.withSymbolConfiguration(configuration) ?? image
            let size = configured.size
            let drawRect = NSRect(x: left,
                                  y: (bounds.height - size.height) / 2,
                                  width: size.width, height: size.height)
            contentColor.set()
            configured.isTemplate = true
            configured.draw(in: drawRect)
        }
        let textLeft = symbol.isEmpty ? left : left + 20
        let attributes: [NSAttributedString.Key: Any] = [
            .font: isHeader ? NSFont.systemFont(ofSize: 10, weight: .semibold)
                            : NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .regular),
            .foregroundColor: contentColor,
        ]
        let owner = title as NSString
        let textSize = owner.size(withAttributes: attributes)
        // A narrow folder column must ellipsize the name instead of sliding it under the count.
        var titleAttributes = attributes
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        titleAttributes[.paragraphStyle] = paragraph
        let textRect = NSRect(x: textLeft, y: (bounds.height - textSize.height) / 2,
                              width: max(bounds.width - textLeft - (count >= 0 ? 30 : 10), 12),
                              height: textSize.height)
        owner.draw(in: textRect, withAttributes: titleAttributes)
        if count >= 0 {
            let label = "\(count)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: keySelected ? NSColor.white.withAlphaComponent(0.8)
                                              : NSColor.tertiaryLabelColor,
            ]
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: bounds.maxX - size.width - 10,
                                   y: (bounds.height - size.height) / 2), withAttributes: attrs)
        }
        super.draw(dirtyRect)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { !isHeader }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityValue() -> Any? { selected ? "已选中" : nil }
}

// MARK: - Body text view

/// The editor. Its job is to keep image payloads intact: the stock drop path would
/// re-encode a PNG through TIFF (and blow a 200 KB screenshot past a megabyte), so a
/// paste/drop that carries image bytes is routed to the controller instead.
private final class NoteBodyTextView: NSTextView {
    var onImageInsert: ((Data, String) -> Bool)?
    var onMarkedTextChange: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    /// AppKit's `initWithFrame:` re-dispatches `initWithFrame:textContainer:` on the actual
    /// class, so a subclass that declares only `init(frame:)` gets Swift's
    /// `_unimplementedInitializer` stub there — building the view traps with SIGTRAP
    /// (「Use of unimplemented initializer 'init(frame:textContainer:)'」). Both inits may
    /// therefore run for one instance, which `commonInit` tolerates.
    override init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        commonInit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func commonInit() {
        // `initWithFrame:` gives a text view its storage, layout manager and container.
        // Image bytes arrive as file URLs (Finder) or raw bitmaps (Preview, a browser).
        // `readablePasteboardTypes` is getter-only on this SDK, so the accepted drag types
        // are widened directly; every drop is handled before `super` sees it.
        registerForDraggedTypes([.string, .rtf, .rtfd, .html, .fileURL, .png, .tiff])
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if let payload = NotePasteboard.imageData(pasteboard),
           onImageInsert?(payload, NoteRichText.imageExtension(payload) ?? "png") == true {
            return
        }
        super.paste(sender)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChange?()
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChange?()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if NotePasteboard.imageData(sender.draggingPasteboard) != nil { return .copy }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if let payload = NotePasteboard.imageData(pasteboard),
           onImageInsert?(payload, NoteRichText.imageExtension(payload) ?? "png") == true {
            return true
        }
        return super.performDragOperation(sender)
    }
}

// MARK: - Row cell

/// One list row: 首行 as the title, the body's continuation folded onto a second
/// line, then 相对时间 · 字数 · 标签. Every label spans the row on purpose — a
/// trailing element is what squeezed the HUD rows to 4 pt (see AGENTS.md).
private final class NoteRowCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("noteRow")

    private let titleLabel = NSTextField(labelWithString: "")
    private let excerptLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private var rowSelected = false
    private var rowPinned = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // The table's reuse queue keys on this, so `makeView` can hand a recycled row
        // back instead of allocating one per reload.
        identifier = Self.reuseIdentifier
        wantsLayer = true

        titleLabel.font = Theme.bodyMedium()
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        excerptLabel.font = Theme.caption()
        excerptLabel.textColor = .secondaryLabelColor
        excerptLabel.lineBreakMode = .byTruncatingTail

        metaLabel.font = Theme.caption()
        metaLabel.textColor = .tertiaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail

        for label in [titleLabel, excerptLabel, metaLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        // A hidden label still occupies the height its constraints demand, so the meta
        // line gets TWO mutually exclusive top anchors instead of a negative constant
        // hack: a one-line note reads title + meta with no blank middle line.
        let toExcerpt = metaLabel.topAnchor.constraint(equalTo: excerptLabel.bottomAnchor,
                                                     constant: 3)
        let toTitle = metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4)
        metaTopToExcerpt = toExcerpt
        metaTopToTitle = toTitle
        toTitle.isActive = false
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            excerptLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            excerptLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            excerptLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            metaLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            metaLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            toExcerpt,
        ])
    }

    private var metaTopToExcerpt: NSLayoutConstraint?
    private var metaTopToTitle: NSLayoutConstraint?

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    static func dequeue(from tableView: NSTableView) -> NoteRowCell {
        (tableView.makeView(withIdentifier: reuseIdentifier, owner: nil) as? NoteRowCell)
            ?? NoteRowCell(frame: .zero)
    }

    func apply(selected: Bool) {
        guard rowSelected != selected else { return }
        rowSelected = selected
        needsDisplay = true
    }

    func configure(note: Note, selected: Bool, folderName: String) {
        rowSelected = selected
        rowPinned = note.pinned
        titleLabel.stringValue = note.previewText.isEmpty ? "（空便签）" : note.previewText
        let excerpt = note.excerptText
        excerptLabel.stringValue = excerpt
        excerptLabel.isHidden = excerpt.isEmpty
        metaTopToExcerpt?.isActive = !excerpt.isEmpty
        metaTopToTitle?.isActive = excerpt.isEmpty
        metaLabel.isHidden = false

        var meta = "\(NoteFormat.relativeDate(note.modified)) · \(NoteFormat.characterCount(note.characterCount))"
        if note.pinned { meta = "置顶 · " + meta }
        // An image or a table never reaches the preview text as itself, so the row says
        // what is in there instead of looking like a two-word note.
        if note.hasRichBody { meta += " · 图文" }
        if !folderName.isEmpty { meta += " · " + folderName }
        let tags = note.tagSummary(limit: 2)
        if !tags.isEmpty { meta += " " + tags }
        metaLabel.stringValue = meta

        toolTip = "\(NoteFormat.fullDate(note.modified)) · \(note.characterCount) 字\n\n"
            + (note.text.count > 400 ? String(note.text.prefix(400)) + "…" : note.text)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 4, dy: 1)
        if rowSelected {
            let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
            Theme.accent.withAlphaComponent(0.16).setFill()
            path.fill()
            Theme.accent.withAlphaComponent(0.5).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        if rowPinned {
            let bar = NSBezierPath(roundedRect: NSRect(x: rect.minX + 3, y: rect.minY + 10,
                                                      width: 3, height: rect.height - 20),
                                   xRadius: 1.5, yRadius: 1.5)
            Theme.accent.setFill()
            bar.fill()
        }
        super.draw(dirtyRect)
    }
}

// MARK: - Chips

private enum NoteChipKind: Hashable {
    case all
    case pinned
    case tag(String, count: Int)
}

/// Hand-painted pill: macOS 26 ignores `bezelColor` on the rounded bezel (the reason
/// `Theme.AccentButton` draws its own fill), and a stock inline bezel has no way to
/// carry an accent "active" state.
private final class NoteChipButton: NSButton {
    let kind: NoteChipKind
    private let isActive: Bool

    init(kind: NoteChipKind, title: String, active: Bool) {
        self.kind = kind
        self.isActive = active
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        setButtonType(.momentaryPushIn)
        font = Theme.caption()
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: Theme.caption(),
            .foregroundColor: active ? Theme.accentDeep : NSColor.secondaryLabelColor,
        ])
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityLabel("筛选：\(title)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 22, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        if isActive {
            Theme.accent.withAlphaComponent(isHighlighted ? 0.30 : 0.18).setFill()
            path.fill()
            Theme.accent.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 1
            path.stroke()
        } else {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : 0.06).setFill()
            path.fill()
            NSColor.labelColor.withAlphaComponent(0.10).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        super.draw(dirtyRect)
    }
}

// MARK: - Small view support

/// Placeholder over the text view. Hit testing is off so the click that should focus
/// the editor is never eaten by the label.
private final class NotePassthroughLabel: NSTextField {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        backgroundColor = .clear
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = false
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Pasteboard

/// Image-only pasteboard reading, kept out of the controller so the rules (a real
/// string always wins; Finder-copied image files count) are written in one place.
private nonisolated enum NotePasteboard {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "webp", "heic", "heif",
    ]

    static func imageData(_ pasteboard: NSPasteboard) -> Data? {
        guard pasteboard.string(forType: .string) == nil else { return nil }
        // A rich text payload (Word, a browser) carries its own formatting — that paste
        // must go through the text view, not be flattened into a lone image.
        if pasteboard.data(forType: .rtf) != nil || pasteboard.data(forType: .html) != nil {
            return nil
        }
        if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            return data
        }
        // `urls(forType:)` is not in every SDK, so the ObjC reading API plus a
        // conditional cast is used.
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: ["public.image"],
        ]
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
        for url in urls where imageExtensions.contains(url.pathExtension.lowercased()) {
            if let data = try? Data(contentsOf: url) { return data }
        }
        return nil
    }
}

private nonisolated enum NotePasteboardError: LocalizedError, Sendable {
    case decodeFailed

    var errorDescription: String? { "无法读取剪贴板里的图片" }
}

private extension NSMenuItem {
    /// A root-folder move carries `NSNull` (there is no UUID for "no folder"), so the
    /// id is resolved in one place rather than at each call site.
    var representedFolderID: UUID? {
        representedObject as? UUID
    }
}

private extension Array {
    /// Selection arithmetic runs past both ends (last row deleted, empty list), and an
    /// out-of-range subscript is a crash rather than a nil.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
