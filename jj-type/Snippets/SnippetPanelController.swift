//
//  SnippetPanelController.swift
//  jj-type
//
//  The 快捷片段 picker: one non-activating HUD (same skeleton as the clipboard
//  history panel), type to filter, ⏎ inserts the snippet into the app that was
//  frontmost when the panel opened, esc / outside click dismisses.
//
//  Insertion contract (the whole point of the module):
//  ① the user's clipboard comes back byte-for-byte. A full snapshot of every item
//     and every type is taken BEFORE the write and restored afterwards, guarded by
//     "changeCount moved by exactly one AND the string is still our payload", so a
//     copy the user made during the window is never clobbered (TextCaptureService's
//     `.restore` policy). ② the transient payload never lands in the clipboard
//     history: the window is bracketed by
//     `ClipboardHistoryService.beginTransientCapture()/endTransientCapture(recordCurrent:)`.
//     ③ without the Accessibility grant there is no synthetic ⌘V: the content is
//     copied instead and a Chinese alert says why (and offers the settings pane).
//
//  Trigger is a global HOTKEY only. There is deliberately no ambient keyDown tap
//  ("type `;` and it expands") — see the privacy note in AGENTS.md.
//

import AppKit

final class SnippetPanelController: NSWindowController {
    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let scroll = NSScrollView()
    /// Single height-controlled slot holding BOTH the result list and the inline
    /// editor: pinning them separately let the footer follow a zero-height scroll.
    private let slot = NSView()
    private let editor = SnippetEditorView()
    private let footerLabel = NSTextField(labelWithString: "")
    /// Row menu: 编辑 / 上移 / 下移 / 删除. Rebuilt per invocation (`menuNeedsUpdate`)
    /// because the enabled state depends on the row under the cursor.
    private let rowMenu = NSMenu()
    private var slotHeightConstraint: NSLayoutConstraint!
    private var outsideMonitors: [Any] = []
    private var keyMonitor: Any?

    private var store = SnippetStore.shared
    /// Snapshot of the paste target, taken before the panel shows up.
    private var previousApp: NSRunningApplication?
    private var filtered: [Snippet] = []
    private var rows: [SnippetRow] = []
    private var selectedIndex = -1
    private var isEditorOpen = false
    /// The row a context menu was opened for. `selectedIndex` drives the keyboard
    /// actions, so a right-click on a DIFFERENT row must not act on the highlight.
    private var contextSnippet: Snippet?
    /// Set while a modal dialog (the delete confirmation) runs: the outside-click
    /// monitors must not dismiss the HUD behind it, and the local key monitor must
    /// not re-enter the same action.
    private var insideModal = false

    /// Same coalescing constants as the launcher / clipboard panel: keystroke
    /// filtering at 60 ms, the (expensive, re-blurring) HUD resize at 250 ms.
    private var filterGeneration = 0
    private var pendingFilter: DispatchWorkItem?
    private static let filterDelay: TimeInterval = 0.06
    private var resizeGeneration = 0
    private var pendingResize: DispatchWorkItem?
    private static let resizeDelay: TimeInterval = 0.25

    private static let width: CGFloat = 600
    private static let rowHeight: CGFloat = 46
    private static let maxVisibleRows = 7
    private static let editorHeight: CGFloat = 246

    private static let listFooterText =
        "↑↓ 选择 · ⏎ 插入 · ⌘⏎ 仅复制 · ⌘N 新建 · ⌘↑↓ 排序 · ⌘⌫ 删除 · 右键编辑"
    private static let editorFooterText = "⌘⏎ 保存 · esc 返回 · 内容里可用 {{date}} {{date:yyyy-MM}} {{time}} {{clipboard}} {{uuid}}"

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    convenience init() {
        let panel = SnippetPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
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

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    /// The hotkey entry point: closes a visible panel, opens a hidden one.
    /// `store` is optional rather than defaulted to `.shared` because a default
    /// argument is evaluated in a NONisolated context, which cannot touch the
    /// main-actor store.
    func toggle(store: SnippetStore? = nil) {
        if isVisible {
            dismiss()
        } else {
            present(store: store)
        }
    }

    func present(store: SnippetStore? = nil) {
        self.store = store ?? .shared
        // Paste target = whoever is focused BEFORE our panel shows up.
        previousApp = NSWorkspace.shared.frontmostApplication
        cancelPendingFilter()
        cancelPendingResize()
        showList(focusSearch: false)
        searchField.stringValue = ""
        editor.conflictChecker = { [weak self] keyword, id in
            self?.store.duplicateKeywordWarning(for: keyword, excluding: id)
        }
        editor.onSave = { [weak self] snippet in self?.saveFromEditor(snippet) }
        editor.onCancel = { [weak self] in self?.showList(focusSearch: true) }
        rebuildRows(immediateResize: true)
        positionWindow()
        guard let window else { return }
        // orderFrontRegardless, NOT makeKeyAndOrderFront: `orderFront` is a no-op
        // while the app is inactive — which is exactly our case.
        window.orderFrontRegardless()
        window.makeKey()
        window.makeFirstResponder(searchField)
        installOutsideMonitors()
        installKeyMonitor()

        // Safety net (launcher/clipboard pattern): if this Space refuses to give the
        // non-activating panel key status, activate so typing always works.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window,
                  window.isVisible, !window.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKey()
            // The editor steals focus the moment it opens, so re-focusing the search
            // field here would type the user's next characters into the wrong view.
            if !self.isEditorOpen {
                window.makeFirstResponder(self.searchField)
            }
        }
    }

    /// Single dismissal path (esc / outside click / after an insert).
    func dismiss() {
        cancelPendingFilter()
        cancelPendingResize()
        removeOutsideMonitors()
        removeKeyMonitor()
        saveFrame()
        // A half-typed new snippet must not leak into the next session.
        showList(focusSearch: false)
        contextSnippet = nil
        // Resign explicitly: when the last action was an edit, the text view stays
        // first responder, and `makeFirstResponder(searchField)` is a NO-OP when it
        // already owns focus — the next open would land typed into the body field.
        window?.makeFirstResponder(nil)
        window?.orderOut(nil)
    }

    // MARK: - Layout

    private func buildLayout(in content: NSView) {
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 20, weight: .light)
        searchField.placeholderString = "搜索片段关键词…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("snippet"))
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
        rowMenu.delegate = self
        // Enabled state is decided per row here, so AppKit's automatic validation
        // (which needs a target+action match on the responder chain) stays out of it.
        rowMenu.autoenablesItems = false
        tableView.menu = rowMenu

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        slot.translatesAutoresizingMaskIntoConstraints = false
        editor.translatesAutoresizingMaskIntoConstraints = false
        editor.isHidden = true

        footerLabel.font = Theme.caption()
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.alignment = .right
        footerLabel.stringValue = Self.listFooterText
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(searchField)
        content.addSubview(separator)
        content.addSubview(slot)
        content.addSubview(footerLabel)
        slot.addSubview(scroll)
        slot.addSubview(editor)

        slotHeightConstraint = slot.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            searchField.heightAnchor.constraint(equalToConstant: 26),

            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            separator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),

            slot.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            slot.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            slot.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 6),
            slotHeightConstraint,

            scroll.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: slot.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: slot.bottomAnchor),

            editor.leadingAnchor.constraint(equalTo: slot.leadingAnchor, constant: 10),
            editor.trailingAnchor.constraint(equalTo: slot.trailingAnchor, constant: -10),
            editor.topAnchor.constraint(equalTo: slot.topAnchor),
            editor.bottomAnchor.constraint(equalTo: slot.bottomAnchor),

            footerLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            footerLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footerLabel.topAnchor.constraint(equalTo: slot.bottomAnchor, constant: 6),
            footerLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
    }

    /// Restores the last-used origin when it is still on a live screen; otherwise
    /// the launcher placement (centred below the menu bar on the pointer's screen).
    /// Only the ORIGIN is trusted — width/height come from the current row count.
    private func positionWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        var frame = window.frame
        frame.size = NSSize(width: Self.width,
                            height: max(90, content.fittingSize.height))
        let pointer = NSEvent.mouseLocation
        let pointerScreen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        if let saved = store.panelFrame,
           let savedScreen = NSScreen.screens.first(where: {
               $0.frame.contains(saved.origin) || $0.frame.intersects(saved)
           }) {
            let visible = savedScreen.visibleFrame
            frame.origin.x = min(max(saved.origin.x, visible.minX + 8),
                                 visible.maxX - frame.width - 8)
            frame.origin.y = min(max(saved.origin.y, visible.minY + 8),
                                 visible.maxY - frame.height - 8)
        } else if let visible = pointerScreen?.visibleFrame {
            frame.origin.x = min(max(visible.midX - frame.width / 2, visible.minX + 8),
                                 visible.maxX - frame.width - 8)
            frame.origin.y = visible.maxY - frame.height - min(140, visible.height * 0.2)
        }
        window.setFrame(frame, display: false)
    }

    private func saveFrame() {
        guard let window, window.isVisible else { return }
        store.panelFrame = window.frame
    }

    // MARK: - Filter / resize coalescing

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

    /// ⏎ / ↑↓ arrive inside the debounce window: apply the pending query first so
    /// the inserted row is the one that matches what is actually in the field.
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

    /// Top edge stays put; a same-height refresh skips the relayout entirely (the
    /// HUD blur is by far the most expensive thing a keystroke could trigger).
    private func applyRowGeometry() {
        guard let window, let content = window.contentView else { return }
        let visibleRows = min(max(rows.count, 1), Self.maxVisibleRows)
        let targetHeight = isEditorOpen
            ? Self.editorHeight
            : CGFloat(visibleRows) * Self.rowHeight
        let heightChanged = abs(slotHeightConstraint.constant - targetHeight) > 0.5
        slotHeightConstraint.constant = targetHeight
        guard heightChanged else { return }
        content.layoutSubtreeIfNeeded()
        let height = max(90, content.fittingSize.height)
        guard abs(window.frame.height - height) > 0.5 else { return }
        var frame = window.frame
        let top = frame.maxY
        frame.size = NSSize(width: Self.width, height: height)
        frame.origin.y = top - height
        window.setFrame(frame, display: true)
    }

    // MARK: - Rows

    /// `selectID` makes the highlight follow a moved row; `selectionIndex` keeps the
    /// cursor in place when the row under it disappears (a delete).
    private func rebuildRows(immediateResize: Bool = false,
                             selectID: UUID? = nil,
                             selectionIndex: Int? = nil) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        filtered = store.search(query)
        var next: [SnippetRow] = filtered.map { .snippet($0) }
        // 「新建片段…」 is the fallback row: only when nothing matches.
        if next.isEmpty { next.append(.create(query: query)) }
        rows = next
        tableView.reloadData()
        var target = rows.isEmpty ? -1 : 0
        if let selectID, let match = Self.rowIndex(in: rows, for: selectID) {
            target = match
        } else if let selectionIndex {
            target = rows.isEmpty ? -1 : max(0, min(selectionIndex, rows.count - 1))
        }
        selectedIndex = target
        applySelection()
        if immediateResize {
            cancelPendingResize()
            applyRowGeometry()
        } else {
            scheduleResize()
        }
    }

    private static func rowIndex(in rows: [SnippetRow], for id: UUID) -> Int? {
        rows.firstIndex {
            if case .snippet(let snippet) = $0 { return snippet.id == id }
            return false
        }
    }

    private func applySelection() {
        guard selectedIndex >= 0, selectedIndex < rows.count else {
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
        guard !rows.isEmpty else { return }
        selectedIndex = max(0, min(rows.count - 1, selectedIndex + delta))
        applySelection()
    }

    // MARK: - Actions

    private func submit() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < rows.count else { return }
        switch rows[selectedIndex] {
        case .snippet(let snippet):
            // Resolve variables ({{clipboard}} reads the pasteboard) BEFORE the
            // write that temporarily replaces it.
            let text = snippet.expandedContent
            store.recordUse(id: snippet.id)
            // Dismiss first so the synthetic ⌘V never lands on the outgoing HUD.
            dismiss()
            SnippetInserter.insert(text: text, previousApp: previousApp)
        case .create(let query):
            openEditor(snippet: nil, prefillKeyword: query)
        }
    }

    /// ⌘⏎: copy the content without pasting. A real user copy, so the clipboard
    /// recorder keeps it and the pasteboard is NOT restored.
    private func copyOnlySelected() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < rows.count else { return }
        guard case .snippet(let snippet) = rows[selectedIndex] else { return }
        let text = snippet.expandedContent
        dismiss()
        SnippetInserter.copyOnly(text)
        CaptureToast.shared.show("已复制「\(snippet.displayTitle)」", symbol: "doc.on.doc")
    }

    @objc private func rowClicked() {
        // A right-click only opens the row menu — it must never insert the snippet,
        // and the highlight follows the row under the cursor.
        if NSApp.currentEvent?.type == .rightMouseDown {
            let row = tableView.clickedRow
            guard row >= 0, row < rows.count else { return }
            selectedIndex = row
            applySelection()
            return
        }
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count else { return }
        selectedIndex = row
        submit()
    }

    // MARK: - Row management (edit / delete / reorder)

    private var selectedSnippet: Snippet? {
        guard selectedIndex >= 0, selectedIndex < rows.count,
              case .snippet(let snippet) = rows[selectedIndex] else { return nil }
        return snippet
    }

    private func edit(snippet: Snippet?) {
        guard let snippet else {
            CaptureToast.shared.show("先选一条片段", symbol: "cursorarrow.click")
            return
        }
        openEditor(snippet: snippet)
    }

    private func delete(snippet: Snippet?) {
        guard let snippet else {
            CaptureToast.shared.show("先选一条片段", symbol: "cursorarrow.click")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除这个片段？"
        alert.informativeText = "「\(snippet.displayTitle)」将被永久删除，无法撤销。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard runModalSuppressed({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        let row = selectedIndex
        store.delete(id: snippet.id)
        rebuildRows(immediateResize: true, selectionIndex: row)
        CaptureToast.shared.show("已删除片段「\(snippet.displayTitle)」", symbol: "trash")
    }

    /// Reorder edits the LIBRARY (`sortIndex`), so it only means something while the
    /// list actually shows the library: under a query the rows are ranked by relevance
    /// and a move would be invisible. Says so instead of doing nothing.
    private func move(snippet: Snippet?, up: Bool) {
        guard let snippet else {
            CaptureToast.shared.show("先选一条片段", symbol: "cursorarrow.click")
            return
        }
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty else {
            CaptureToast.shared.show("搜索时按相关度排序，清空搜索词才能调整顺序",
                                     symbol: "arrow.up.arrow.down")
            return
        }
        guard let from = store.snippets.firstIndex(where: { $0.id == snippet.id }) else { return }
        let to = up ? from - 1 : from + 1
        guard to >= 0, to < store.snippets.count else {
            CaptureToast.shared.show(up ? "已经在最前面" : "已经在最后面", symbol: "arrow.up.arrow.down")
            return
        }
        store.move(from: from, to: to)
        rebuildRows(immediateResize: true, selectID: snippet.id)
    }

    /// Wrap `runModal` so the HUD survives its own dialog: the global mouse monitor
    /// would otherwise read the alert's button click as "clicked outside" and close
    /// the panel underneath it.
    private func runModalSuppressed<T>(_ body: () -> T) -> T {
        insideModal = true
        defer { insideModal = false }
        return body()
    }

    @objc private func menuEdit() { edit(snippet: contextSnippet) }
    @objc private func menuDelete() { delete(snippet: contextSnippet) }
    @objc private func menuMoveUp() { move(snippet: contextSnippet, up: true) }
    @objc private func menuMoveDown() { move(snippet: contextSnippet, up: false) }

    // MARK: - Inline editor

    private func openEditor(snippet: Snippet?, prefillKeyword: String = "") {
        editor.beginEditing(snippet, prefillKeyword: prefillKeyword)
        isEditorOpen = true
        scroll.isHidden = true
        editor.isHidden = false
        footerLabel.stringValue = Self.editorFooterText
        cancelPendingFilter()
        cancelPendingResize()
        applyRowGeometry()
        window?.makeFirstResponder(editor.firstResponderTarget)
    }

    private func showList(focusSearch: Bool) {
        if isEditorOpen {
            isEditorOpen = false
            editor.isHidden = true
            scroll.isHidden = false
            footerLabel.stringValue = Self.listFooterText
            cancelPendingResize()
            applyRowGeometry()
        }
        if focusSearch { window?.makeFirstResponder(searchField) }
    }

    private func saveFromEditor(_ snippet: Snippet) {
        store.save(snippet)
        showList(focusSearch: true)
        rebuildRows(immediateResize: true, selectID: snippet.id)
        CaptureToast.shared.show("已保存片段「\(snippet.displayTitle)」", symbol: "checkmark.circle.fill")
    }

    // MARK: - Monitors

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
        // While the delete confirmation is up, its button click is outside our frame
        // by definition — dismissing here would strand the modal.
        guard !insideModal else { return }
        guard let window, window.isVisible else { return }
        if !window.frame.contains(NSEvent.mouseLocation) {
            dismiss()
        }
    }

    /// Local (panel-only) interception of ⌘⏎ / ⌘N / esc: the field editor's
    /// doCommandBy callback cannot reliably read the ⌘ modifier, and an NSTextView
    /// never routes esc back through the delegate.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Only Sendable values cross into `assumeIsolated` (its operation is
            // `@Sendable`, and NSEvent does not conform to Sendable).
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let query = self.searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let swallow = MainActor.assumeIsolated {
                self.handleKey(keyCode: keyCode, mods: mods, prefillQuery: query)
            }
            return swallow ? nil : event
        }
    }

    /// Returns true when the key event is consumed.
    private func handleKey(keyCode: UInt16, mods: NSEvent.ModifierFlags, prefillQuery: String) -> Bool {
        // Every key while a modal dialog is up belongs to that dialog.
        guard !insideModal else { return false }
        // ⌘⏎ (keyCode 36): save while editing, copy-only while listing.
        if keyCode == 36, mods.contains(.command) {
            if isEditorOpen {
                _ = editor.commit()
            } else {
                copyOnlySelected()
            }
            return true
        }
        // ⌘N (keyCode 45): new snippet from either state.
        if keyCode == 45, mods.contains(.command), !mods.contains(.option) {
            openEditor(snippet: nil, prefillKeyword: prefillQuery)
            return true
        }
        if !isEditorOpen {
            // ⌘⌫ (keyCode 51): delete the highlighted snippet (confirmed). In the
            // editor ⌘⌫ stays text editing — deleting text must never delete a row.
            if keyCode == 51, mods.contains(.command) {
                delete(snippet: selectedSnippet)
                return true
            }
            // ⌘↑ / ⌘↓ (126/125): reorder within the library.
            if mods.contains(.command), keyCode == 126 || keyCode == 125 {
                move(snippet: selectedSnippet, up: keyCode == 126)
                return true
            }
        }
        // esc inside the editor returns to the list (the text view swallows
        // cancelOperation, so the delegate never sees it).
        if keyCode == 53, isEditorOpen {
            showList(focusSearch: true)
            return true
        }
        return false
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }
}

private enum SnippetRow {
    case snippet(Snippet)
    /// Secondary row: nothing matched, offer to create (carrying the typed query
    /// in as the pre-filled keyword).
    case create(query: String)
}

// MARK: - Row menu

extension SnippetPanelController: NSMenuDelegate {
    /// Rebuilt on every invocation: the row under the cursor decides both the target
    /// and whether 上移/下移 are meaningful (a query ranks by relevance, not order).
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard menu === rowMenu else { return }
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : selectedIndex
        guard row >= 0, row < rows.count, case .snippet(let snippet) = rows[row] else {
            contextSnippet = nil
            return
        }
        contextSnippet = snippet

        let edit = NSMenuItem(title: "编辑「\(snippet.displayTitle)」…",
                              action: #selector(menuEdit), keyEquivalent: "")
        edit.target = self
        menu.addItem(edit)

        let moving = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let libraryIndex = store.snippets.firstIndex { $0.id == snippet.id }
        let up = NSMenuItem(title: moving ? "上移" : "上移（清空搜索词后可用）",
                            action: #selector(menuMoveUp), keyEquivalent: "")
        let down = NSMenuItem(title: "下移", action: #selector(menuMoveDown), keyEquivalent: "")
        up.target = self
        down.target = self
        up.isEnabled = moving && libraryIndex != 0
        down.isEnabled = moving && libraryIndex != store.snippets.count - 1
        menu.addItem(up)
        menu.addItem(down)

        menu.addItem(.separator())
        let delete = NSMenuItem(title: "删除片段…", action: #selector(menuDelete), keyEquivalent: "")
        delete.target = self
        menu.addItem(delete)
    }
}

// MARK: - Search field behaviour

extension SnippetPanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        // Typing means "search again", so an open editor folds back first.
        if isEditorOpen { showList(focusSearch: false) }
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
            if isEditorOpen {
                showList(focusSearch: true)
            } else {
                dismiss()
            }
            return true
        default:
            return false
        }
    }
}

// MARK: - Table

extension SnippetPanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        // Reused cells, exactly as in the clipboard panel.
        let cell = (tableView.makeView(withIdentifier: SnippetCell.reuseIdentifier, owner: self)
            as? SnippetCell) ?? SnippetCell(frame: .zero)
        switch rows[row] {
        case .snippet(let snippet):
            cell.configure(snippet: snippet, relativeFormatter: Self.relativeFormatter)
        case .create(let query):
            cell.configureCreate(query: query)
        }
        return cell
    }
}

/// One reusable result row: keyword badge + name + one-line preview · updated time.
private final class SnippetCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("snippetResultCell")

    private let badge = SnippetKeywordBadge()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        badge.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = Theme.bodyMedium()
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = Theme.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(badge)
        addSubview(textStack)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.heightAnchor.constraint(equalToConstant: 22),

            textStack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(snippet: Snippet, relativeFormatter: RelativeDateTimeFormatter) {
        badge.setKeyword(snippet.normalizedKeyword.isEmpty ? "·" : snippet.normalizedKeyword)
        titleLabel.stringValue = snippet.displayTitle
        let preview = snippet.oneLinePreview.isEmpty ? "（空内容）" : snippet.oneLinePreview
        var detail = preview
        if snippet.lineCount > 1 { detail += " · \(snippet.lineCount) 行" }
        if let stamp = snippet.updatedAt ?? snippet.createdAt {
            detail += " · 更新于 \(relativeFormatter.localizedString(for: stamp, relativeTo: Date()))"
        }
        detailLabel.stringValue = detail
    }

    func configureCreate(query: String) {
        badge.setKeyword("＋")
        if query.isEmpty {
            titleLabel.stringValue = "新建片段…"
            detailLabel.stringValue = "关键词 + 内容，保存后即可用 ⏎ 插入"
        } else {
            titleLabel.stringValue = "新建片段「\(query)」"
            detailLabel.stringValue = "按 ⏎ 在面板内填写内容并保存"
        }
    }
}

/// Rounded keyword chip in front of every row — the field the user actually types,
/// so it gets the accent treatment. `updateLayer` keeps light/dark correct.
private final class SnippetKeywordBadge: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = Theme.accent
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setKeyword(_ text: String) {
        // Width follows the label through the leading/trailing padding constraints,
        // so the chip only needs a re-layout when the text actually changes.
        guard label.stringValue != text else { return }
        label.stringValue = text
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 6
        layer?.backgroundColor = Theme.accent.withAlphaComponent(0.14).cgColor
    }
}

/// Name + keyword + content form, used inline by the panel AND embeddable in a
/// settings page (that is the module's editor-page surface: build a list from
/// `SnippetStore.snippets` and hand each row here via `beginEditing(_:)`).
final class SnippetEditorView: NSView {
    /// Assembled record for the host to persist (`onSave` fires only when valid).
    var onSave: ((Snippet) -> Void)?
    var onCancel: (() -> Void)?
    /// Host supplies the Chinese conflict text: `SnippetStore.duplicateKeywordWarning`.
    var conflictChecker: ((String, UUID?) -> String?)?

    private let nameField = NSTextField()
    private let keywordField = NSTextField()
    private let contentScroll = NSScrollView()
    private let contentTextView = NSTextView(usingTextLayoutManager: true)
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let saveButton = Theme.primaryButton("保存", symbol: "checkmark")
    private let cancelButton = Theme.button("取消")
    /// The record being edited (nil = a brand-new snippet).
    private var editing: Snippet?

    /// What the host should make first responder when the editor appears.
    var firstResponderTarget: NSView { nameField }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        for field in [nameField, keywordField] {
            field.font = Theme.body()
            field.translatesAutoresizingMaskIntoConstraints = false
            field.delegate = self
        }
        nameField.placeholderString = "邮箱签名"
        keywordField.placeholderString = "mailsig"
        keywordField.font = Theme.mono()

        contentTextView.font = Theme.body()
        contentTextView.isRichText = false
        contentTextView.allowsUndo = true
        contentTextView.isAutomaticQuoteSubstitutionEnabled = false
        contentTextView.isAutomaticDashSubstitutionEnabled = false
        contentTextView.backgroundColor = .textBackgroundColor
        contentTextView.textContainerInset = NSSize(width: 4, height: 6)
        contentScroll.documentView = contentTextView
        contentScroll.hasVerticalScroller = true
        contentScroll.borderType = .noBorder
        contentScroll.drawsBackground = true
        contentScroll.backgroundColor = .textBackgroundColor
        contentScroll.wantsLayer = true
        contentScroll.layer?.cornerRadius = 6
        contentScroll.layer?.borderWidth = 1
        applyContentBorder()
        contentScroll.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = Theme.caption()
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.maximumNumberOfLines = 2
        hintLabel.lineBreakMode = .byWordWrapping
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        let buttons = NSStackView(views: [hintLabel, cancelButton, saveButton])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 10
        buttons.distribution = .equalCentering
        buttons.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hintLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let nameColumn = Self.labeledColumn("名称", nameField)
        let keywordColumn = Self.labeledColumn("关键词", keywordField)
        let columns = NSStackView(views: [nameColumn, keywordColumn])
        columns.orientation = .horizontal
        columns.distribution = .fillEqually
        columns.spacing = 12
        columns.translatesAutoresizingMaskIntoConstraints = false

        addSubview(columns)
        addSubview(contentScroll)
        addSubview(buttons)
        NSLayoutConstraint.activate([
            columns.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            columns.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            columns.topAnchor.constraint(equalTo: topAnchor, constant: 2),

            contentScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            contentScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            contentScroll.topAnchor.constraint(equalTo: columns.bottomAnchor, constant: 10),
            contentScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),

            buttons.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            buttons.topAnchor.constraint(equalTo: contentScroll.bottomAnchor, constant: 8),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// `cgColor` freezes a dynamic NSColor, so the border is re-resolved whenever the
    /// effective appearance flips (the same reason Theme drives its cards via
    /// `updateLayer` instead of `draw(_:)`).
    private func applyContentBorder() {
        contentScroll.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyContentBorder()
    }

    private static func labeledColumn(_ title: String, _ field: NSTextField) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = Theme.caption()
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label, field])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    // MARK: - State

    /// nil = a new snippet. `prefillKeyword` carries the typed query in.
    func beginEditing(_ snippet: Snippet?, prefillKeyword: String = "") {
        editing = snippet
        nameField.stringValue = snippet?.name ?? ""
        keywordField.stringValue = snippet?.keyword ?? prefillKeyword
        contentTextView.string = snippet?.content ?? ""
        setHint(nil)
        needsDisplay = true
    }

    /// Validate + hand the record to `onSave`. false keeps the editor open (the
    /// panel's ⌘⏎ path calls this and simply does nothing on failure).
    @discardableResult
    func commit() -> Bool {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = keywordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let body = contentTextView.string
        if name.isEmpty {
            setHint("请填写片段名称", error: true)
            window?.makeFirstResponder(nameField)
            return false
        }
        if keyword.isEmpty {
            setHint("请填写关键词——面板里输入它就能命中这条片段", error: true)
            window?.makeFirstResponder(keywordField)
            return false
        }
        if keyword.contains(" ") || keyword.contains("\n") {
            setHint("关键词不能包含空格（搜索按空格分词，会永远命中不到）", error: true)
            window?.makeFirstResponder(keywordField)
            return false
        }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setHint("内容为空——至少写一行要插入的文字", error: true)
            window?.makeFirstResponder(contentTextView)
            return false
        }
        if let warning = conflictChecker?(keyword, editing?.id) {
            // Duplicate keywords are explicitly allowed by SnippetStore (the earlier
            // row wins); surface the consequence without blocking the save.
            setHint(warning, error: false)
        }
        var snippet = editing ?? Snippet(id: UUID(), name: name, keyword: keyword, content: body,
                                        createdAt: Date(), sortIndex: 0)
        snippet.name = name
        snippet.keyword = keyword
        snippet.content = body
        snippet.updatedAt = Date()
        onSave?(snippet)
        return true
    }

    private func setHint(_ text: String?, error: Bool = false) {
        hintLabel.stringValue = text ?? variableHint
        hintLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private var variableHint: String {
        "支持变量：{{date}} · {{date:yyyy年MM月}} · {{time}} · {{clipboard}} · {{uuid}}"
    }

    @objc private func saveClicked() {
        if commit() { setHint(nil) }
    }

    @objc private func cancelClicked() {
        onCancel?()
    }
}

extension SnippetEditorView: NSTextFieldDelegate {
    /// ⏎ walks the two single-line fields; the body is multi-line on purpose.
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if control === nameField {
            window?.makeFirstResponder(keywordField)
        } else {
            window?.makeFirstResponder(contentTextView)
        }
        return true
    }
}

// MARK: - Pasteboard mechanics

/// Full pasteboard contents (every item, every type), so the insert can put the
/// user's clipboard back byte-for-byte. TextCaptureService owns an identical
/// struct, but it is `private` there, so this module keeps its own copy.
private struct SnippetPasteboardBackup {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(_ pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            var storage: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    storage[type] = data
                }
            }
            return storage
        }
    }

    func apply(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { storage -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in storage {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

private enum SnippetInserter {
    /// `org.nspasteboard.TransientType` — the same politeness marker the clipboard
    /// service stamps on its own write-backs, so third-party managers skip it too.
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Snapshot → write → ⌘V into the original frontmost app → restore.
    static func insert(text: String, previousApp: NSRunningApplication?) {
        guard AccessibilityPermission.isGranted else {
            // No synthetic keystroke is possible: hand the user a copy instead and
            // keep it on the pasteboard (this is the degraded, visible outcome).
            copyOnly(text)
            presentMissingAccessAlert()
            return
        }
        let pasteboard = NSPasteboard.general
        // Bracket the whole window so neither our payload nor the restore is
        // recorded as a clipboard-history entry.
        ClipboardHistoryService.shared.beginTransientCapture()
        let backup = SnippetPasteboardBackup(pasteboard)
        let previousCount = pasteboard.changeCount
        write(text, to: pasteboard)
        let ourCount = pasteboard.changeCount

        // One beat for the panel to finish closing, mirroring the clipboard service.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            refocus(previousApp)
            postCommandV()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                let restored = restoreIfUntouched(backup,
                                                  written: text,
                                                  ourCount: ourCount,
                                                  previousCount: previousCount,
                                                  pasteboard: pasteboard)
                // More writes than ours = the user copied something during the
                // window: that copy is real, so the recorder must still see it.
                ClipboardHistoryService.shared.endTransientCapture(
                    recordCurrent: !restored && pasteboard.changeCount > previousCount + 1
                )
            }
        }
    }

    /// ⌘⏎ path and the no-Accessibility fallback: plain copy, nothing restored.
    static func copyOnly(_ text: String) {
        // A real user copy must NOT be marked transient: clipboard history records
        // normal copies and skips anything carrying org.nspasteboard.TransientType.
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private static func write(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: transientType)
    }

    /// Puts the clipboard back ONLY when our write was the sole change AND the
    /// payload is still ours — never clobber a copy made by anyone else.
    private static func restoreIfUntouched(_ backup: SnippetPasteboardBackup,
                                           written text: String,
                                           ourCount: Int,
                                           previousCount: Int,
                                           pasteboard: NSPasteboard) -> Bool {
        guard ourCount == previousCount + 1,
              pasteboard.changeCount == ourCount,
              pasteboard.string(forType: .string) == text else { return false }
        backup.apply(to: pasteboard)
        return true
    }

    /// The panel never activates the app, so the target usually still holds focus;
    /// the activation dance is only the safety net for the fallback-activation case
    /// (same bounded pump as ClipboardHistoryService.paste).
    private static func refocus(_ previousApp: NSRunningApplication?) {
        guard let previousApp,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier != previousApp.bundleIdentifier
        else { return }
        previousApp.activate()
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier != previousApp.bundleIdentifier {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private static func postCommandV() {
        let keyCodeV: CGKeyCode = 9 // kVK_ANSI_V
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false)
        keyDown?.flags = CGEventFlags.maskCommand
        keyUp?.flags = CGEventFlags.maskCommand
        keyDown?.post(tap: .cgSessionEventTap)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    /// Only reachable when nothing could be pasted, so taking focus is fine.
    private static func presentMissingAccessAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "片段已复制到剪贴板，但没有自动粘贴"
        alert.informativeText = "自动插入需要「辅助功能」权限（用于模拟 ⌘V）。开启后回到这里按 ⌘⏎ 之外，"
            + "也可以直接手动 ⌘V 粘贴刚才的片段。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "知道了")
        if alert.runModal() == .alertFirstButtonReturn {
            AccessibilityPermission.requestTrust()
            AccessibilityPermission.openSystemSettings()
        }
    }
}

/// Borderless panels cannot become key by default — without key status the search
/// field never receives keystrokes.
private final class SnippetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
