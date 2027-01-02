//
//  ClipboardHistoryPanelController.swift
//  jj-type
//
//  Clipboard history panel on the launcher skeleton: one non-activating HUD,
//  type to filter, ⏎ pastes the selected entry back into the app that was
//  frontmost when the panel opened, ⌘⏎ copies only, esc / outside click
//  dismisses. The panel never activates the app, so the original target keeps
//  its focus ring and only the panel takes keystrokes.
//
//  A 类型 chip (⌥F / click) narrows the list to 文本 / 图片 / 文件, and ⇧⌘E writes
//  the whole history out as JSON (optionally with the file payloads copied next
//  to it).
//

import AppKit
import UniformTypeIdentifiers

final class ClipboardHistoryPanelController: NSWindowController {
    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    /// Type filter pill at the right of the search row.
    private let filterChip = Theme.button("全部", symbol: "square.grid.2x2")
    private var kindFilter = ClipboardKindFilter.all
    private var listHeightConstraint: NSLayoutConstraint!
    private var outsideMonitors: [Any] = []
    /// ⌘⏎ interception: the field editor's doCommandBy callback cannot
    /// reliably read the ⌘ modifier (NSEvent.modifierFlags has already moved
    /// on), so the raw keyDown event is intercepted here instead.
    private var keyMonitor: Any?

    /// Snapshot of the app to paste into, taken when the panel opens.
    private var previousApp: NSRunningApplication?
    private var allEntries: [ClipboardEntry] = []
    private var filtered: [ClipboardEntry] = []
    private var selectedIndex = -1

    /// Same coalescing constants as the launcher: keystroke filtering at 60 ms,
    /// the (expensive, re-blurring) HUD resize at 250 ms.
    private var filterGeneration = 0
    private var pendingFilter: DispatchWorkItem?
    private static let filterDelay: TimeInterval = 0.06
    private var resizeGeneration = 0
    private var pendingResize: DispatchWorkItem?
    private static let resizeDelay: TimeInterval = 0.25

    private static let width: CGFloat = 600
    private static let rowHeight: CGFloat = 46
    private static let maxVisibleRows = 7

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    convenience init() {
        let panel = ClipboardHistoryPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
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

    /// Opens the panel with the current history. `entries` is newest first.
    func present(entries: [ClipboardEntry]) {
        // Paste target = whoever is focused BEFORE our panel shows up.
        previousApp = NSWorkspace.shared.frontmostApplication
        // Pinned rows first — same ordering as the service, applied once here
        // so filtering never has to re-sort.
        allEntries = entries.filter(\.isPinned) + entries.filter { !$0.isPinned }
        kindFilter = ClipboardHistoryPrefs.filter
        renderFilterChip()
        cancelPendingFilter()
        searchField.stringValue = ""
        rebuildRows(immediateResize: true)
        positionWindow()
        guard let window else { return }
        // orderFrontRegardless, NOT makeKeyAndOrderFront: `orderFront` is a
        // no-op while the app is inactive (see LauncherWindowController).
        window.orderFrontRegardless()
        window.makeKey()
        window.makeFirstResponder(searchField)
        installOutsideMonitors()
        installKeyMonitor()

        // Safety net (same as the launcher): if this Space refuses to give the
        // non-activating panel key status, activate so typing always works.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window,
                  window.isVisible, !window.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKey()
            window.makeFirstResponder(self.searchField)
        }
    }

    /// Single dismissal path (esc / outside click / after pasting).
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
        searchField.placeholderString = "搜索剪贴板历史…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        // The pill IS the filter control: one click / ⌥F cycles
        // 全部 → 文本 → 图片 → 文件. Fixed width so the search field never jumps.
        filterChip.target = self
        filterChip.action = #selector(filterChipClicked)
        filterChip.bezelStyle = .roundRect
        filterChip.controlSize = .small
        filterChip.font = .systemFont(ofSize: 11)
        filterChip.toolTip = "按类型筛选（⌥F 切换）"
        filterChip.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clipboard"))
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
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        tableView.menu = contextMenu

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        let footer = NSTextField(labelWithString: "⏎ 粘贴 · ⌘⏎ 仅复制 · ⌘P 固定 · ⌘S 图片另存为 · ⌥⌫ 删除 · ⇧⌘⌫ 清空未固定 · ⌥F 类型 · ⇧⌘E 导出 · 右键更多")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(searchField)
        content.addSubview(filterChip)
        content.addSubview(separator)
        content.addSubview(scroll)
        content.addSubview(emptyLabel)
        content.addSubview(footer)

        listHeightConstraint = scroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            filterChip.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            filterChip.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            filterChip.widthAnchor.constraint(equalToConstant: 92),

            searchField.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: filterChip.leadingAnchor, constant: -10),
            searchField.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            searchField.heightAnchor.constraint(equalToConstant: 26),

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

    /// Horizontally centred below the menu bar on the pointer's screen —
    /// identical placement policy to the launcher.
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

    // MARK: - Filter / resize coalescing (launcher patterns)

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

    /// Top edge stays put; a same-height refresh skips the relayout entirely.
    private func applyRowGeometry() {
        guard let window, let content = window.contentView else { return }
        let visibleRows = min(filtered.count, Self.maxVisibleRows)
        let targetListHeight = filtered.isEmpty ? 26 : CGFloat(visibleRows) * Self.rowHeight
        let heightChanged = abs(listHeightConstraint.constant - targetListHeight) > 0.5
        listHeightConstraint.constant = targetListHeight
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

    private func rebuildRows(immediateResize: Bool = false) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let service = ClipboardHistoryService.shared
        // Type filter first (cheap, and it makes the empty-state hint honest),
        // then the text query.
        var candidates = allEntries.filter { service.matches($0, filter: kindFilter) }
        if !query.isEmpty {
            // Text entries match their content; image entries only match the
            // obvious keywords ("图片" / "image" / "photo"); file entries match
            // their names and paths.
            candidates = candidates.filter { entry in
                switch entry.kind {
                case .text(let text):
                    return text.localizedStandardContains(query)
                case .image:
                    return "图片 image photo".localizedStandardContains(query)
                case .files(let records):
                    return records.contains {
                        $0.displayName.localizedStandardContains(query)
                            || $0.path.localizedStandardContains(query)
                    }
                }
            }
        }
        filtered = candidates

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

    /// Only touches the label when something actually changes.
    private func updateEmptyLabel(query: String) {
        let shouldHide = !filtered.isEmpty
        if emptyLabel.isHidden != shouldHide { emptyLabel.isHidden = shouldHide }
        guard shouldHide else { return }
        let text: String
        if allEntries.isEmpty {
            text = "还没有剪贴板记录 · 复制点什么试试"
        } else if !query.isEmpty {
            text = "没有匹配「\(query)」的记录"
        } else {
            // Filter is on but nothing of that type exists — say which type.
            text = kindFilter.emptyHint
        }
        if emptyLabel.stringValue != text { emptyLabel.stringValue = text }
    }

    // MARK: - Type filter

    @objc private func filterChipClicked() {
        cycleFilter()
    }

    /// 全部 → 文本 → 图片 → 文件 → 全部, remembered across reopenings.
    private func cycleFilter() {
        kindFilter = kindFilter.next
        ClipboardHistoryPrefs.filter = kindFilter
        renderFilterChip()
        cancelPendingFilter()
        rebuildRows(immediateResize: true)
    }

    private func renderFilterChip() {
        filterChip.title = kindFilter.title
        Theme.setSymbol(kindFilter.symbol, on: filterChip)
        // A non-default filter is an active state — tint it so a glance says
        // "the list is narrowed", not "there are only three records".
        filterChip.contentTintColor = kindFilter == .all ? .secondaryLabelColor : Theme.accent
    }

    /// ⇧⌘E: write the history out as JSON, with an optional file copy.
    private func exportHistory() {
        flushPendingFilterIfNeeded()
        guard !allEntries.isEmpty else {
            CaptureToast.shared.show("没有可导出的记录", symbol: "tray")
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出剪贴板历史"
        panel.nameFieldStringValue = "JJType 剪贴板历史.json"
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.json]
        }
        panel.canCreateDirectories = true
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let copyInto: URL?
            if ClipboardHistoryPrefs.exportCopiesFiles {
                copyInto = url.deletingLastPathComponent()
                    .appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) 文件",
                                            isDirectory: true)
            } else {
                copyInto = nil
            }
            let items = self.allEntries
            ClipboardHistoryService.shared.export(entries: items, to: url,
                                                 copyFilesInto: copyInto) { result in
                switch result {
                case .success(let copied):
                    let suffix = copied > 0 ? "（含 \(copied) 个文件副本）" : ""
                    CaptureToast.shared.show("已导出 \(items.count) 条记录\(suffix)",
                                            symbol: "arrow.down.doc")
                case .failure(let error):
                    let message = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                    CaptureToast.shared.show("导出失败：\(message)",
                                             symbol: "exclamationmark.triangle")
                }
            }
        }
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
        let entry = filtered[selectedIndex]
        let previous = previousApp
        // Dismiss first so the synthetic ⌘V never lands on the outgoing HUD.
        dismiss()
        ClipboardHistoryService.shared.paste(entry: entry, previousApp: previous)
    }

    /// ⌘⏎ path (key monitor): copy without pasting, then close.
    private func submitCopyOnly() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        dismiss()
        if ClipboardHistoryService.shared.copyOnly(entry) {
            CaptureToast.shared.show("已复制", symbol: "doc.on.doc")
        } else {
            CaptureToast.shared.show("图片文件已不存在，未复制", symbol: "exclamationmark.triangle")
        }
    }

    /// ⌘S: save the selected image entry as PNG (NSSavePanel). Text entries
    /// get a toast instead of a dead shortcut.
    private func saveSelectedImageAs() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        guard case .image = entry.kind else {
            CaptureToast.shared.show("当前条目不是图片", symbol: "photo")
            return
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "剪贴板图片-\(formatter.string(from: entry.date)).png"
        panel.prompt = "保存"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ClipboardHistoryService.shared.saveImage(entry: entry, to: url)
            CaptureToast.shared.show("图片已保存", symbol: "photo")
        } catch {
            CaptureToast.shared.show(error.localizedDescription,
                                     symbol: "exclamationmark.triangle")
        }
    }

    private func clearUnpinnedWithConfirm() {
        let count = allEntries.filter { !$0.isPinned }.count
        guard count > 0 else {
            CaptureToast.shared.show("没有未固定的条目", symbol: "pin")
            return
        }
        let alert = NSAlert()
        alert.messageText = "清空未固定的剪贴板记录？"
        alert.informativeText = "\(count) 条未固定的记录会被删除，已固定的记录会保留，无法撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ClipboardHistoryService.shared.clearUnpinned()
        allEntries = ClipboardHistoryService.shared.displayEntries
        rebuildRows()
        CaptureToast.shared.show("已清空 \(count) 条未固定记录", symbol: "trash")
    }

    /// ⌥⌫ path (key monitor, utils-8): delete the selected entry in place —
    /// the list rebuilds around the deleted index so the next entry slides
    /// into the selection instead of jumping back to the top.
    private func removeSelectedEntry() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        ClipboardHistoryService.shared.remove(entry)
        if let index = allEntries.firstIndex(where: { $0.id == entry.id }) {
            allEntries.remove(at: index)
        }
        let keptIndex = selectedIndex
        rebuildRows(immediateResize: false)
        // Restore a sensible selection: the entry that took the deleted one's
        // place, clamped for a deleted tail row.
        if !filtered.isEmpty {
            selectedIndex = min(keptIndex, filtered.count - 1)
            applySelection()
        }
    }

    /// ⌘P: pin / unpin in place. Pinning re-sorts the list (pinned rows move
    /// to the top), so the selection follows the ENTRY, not the row index.
    private func togglePinSelectedEntry() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        ClipboardHistoryService.shared.togglePin(entry)
        let updated = ClipboardHistoryService.shared.displayEntries
        allEntries = updated
        rebuildRows(immediateResize: false)
        if let row = filtered.firstIndex(where: { $0.id == entry.id }) {
            selectedIndex = row
            applySelection()
        }
        // The key monitor swallowed ⌘P, so the field editor never shows the
        // character — a toast is the only feedback a pin gets.
        let pinned = entriesPinned(entry)
        CaptureToast.shared.show(pinned ? "已固定" : "已取消固定",
                                 symbol: pinned ? "pin.fill" : "pin.slash")
    }

    private func entriesPinned(_ entry: ClipboardEntry) -> Bool {
        ClipboardHistoryService.shared.entries
            .first(where: { $0.id == entry.id })?.isPinned ?? false
    }

    /// ⌘T: run Vision OCR on the selected image and copy the text. Vision is
    /// CPU heavy and synchronous, so it runs detached; the panel closes first
    /// because the result goes to the clipboard, not to a row.
    private func recognizeSelectedImage() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        guard case .image = entry.kind else {
            CaptureToast.shared.show("当前条目不是图片", symbol: "photo")
            return
        }
        // Read the bytes on the main actor (the service is MainActor-isolated and
        // a few MB off disk is milliseconds), but DECODE + Vision off it: the
        // supplier previously read the file here, which froze the panel right
        // after it closed on a 5K screenshot.
        let payload = ClipboardHistoryService.shared.imageData(for: entry)
        dismiss()
        CaptureToast.shared.show("正在识别文字…", symbol: "text.viewfinder", duration: 20)
        Task { @MainActor in
            let recognized: Result<TextRecognizer.Result, Error> = await Task.detached(
                priority: .userInitiated
            ) {
                guard let payload,
                      let source = NSImage(data: payload),
                      let cgImage = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    return .failure(TextRecognitionError.noText)
                }
                do {
                    return .success(try TextRecognizer.recognize(cgImage))
                } catch {
                    return .failure(error)
                }
            }.value
            switch recognized {
            case .success(let result):
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(result.text, forType: .string)
                CaptureToast.shared.show("已识别 \(result.lineCount) 行文字，已复制",
                                         symbol: "text.viewfinder")
            case .failure(let error):
                CaptureToast.shared.show((error as? LocalizedError)?.errorDescription
                                         ?? "识别文字失败", symbol: "exclamationmark.triangle")
            }
        }
    }

    // MARK: - ⌘⏎ interception

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                // ⌘⏎ (keyCode 36) = copy only — swallow it so the field editor
                // never sees a plain insertNewline for this press.
                if event.keyCode == 36,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                    self.submitCopyOnly()
                    return nil
                }
                // ⇧⌘⌫ = clear every unpinned entry (with confirmation).
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if event.keyCode == 51, mods.contains(.command), mods.contains(.shift) {
                    self.clearUnpinnedWithConfirm()
                    return nil
                }
                // ⌥F = cycle the 全部 / 文本 / 图片 / 文件 filter.
                if event.keyCode == 3, mods.contains(.option), !mods.contains(.command) {
                    self.cycleFilter()
                    return nil
                }
                // ⇧⌘E = export the whole history as JSON.
                if event.keyCode == 14, mods.contains(.command), mods.contains(.shift) {
                    self.exportHistory()
                    return nil
                }
                // ⌘S = save the selected image entry as a PNG file.
                if event.keyCode == 1, mods.contains(.command), !mods.contains(.option) {
                    self.saveSelectedImageAs()
                    return nil
                }
                // ⌥⌫ (keyCode 51) = delete the selected entry (utils-8). The
                // raw-event interception is the ONLY reliable spot — the field
                // editor turns a bare Delete into plain character editing and
                // drops the ⌥ from doCommandBy's view of the world.
                if event.keyCode == 51,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.option) {
                    self.removeSelectedEntry()
                    return nil
                }
                // ⌘P (keyCode 35) = pin / unpin the selected entry.
                if event.keyCode == 35,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                    self.togglePinSelectedEntry()
                    return nil
                }
                // ⌘T (keyCode 17) = OCR the selected image entry.
                if event.keyCode == 17,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                    self.recognizeSelectedImage()
                    return nil
                }
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < filtered.count else { return }
        selectedIndex = row
        submit()
    }

    // MARK: - Context menu actions

    private func contextEntry() -> ClipboardEntry? {
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return nil }
        return filtered[selectedIndex]
    }

    @objc private func contextPaste() {
        submit()
    }

    @objc private func contextCopy() {
        submitCopyOnly()
    }

    @objc private func contextPastePlainText() {
        flushPendingFilterIfNeeded()
        guard selectedIndex >= 0, selectedIndex < filtered.count else { return }
        let entry = filtered[selectedIndex]
        let previous = previousApp
        dismiss()
        ClipboardHistoryService.shared.pastePlainText(entry: entry, previousApp: previous)
    }

    @objc private func contextSaveImage() {
        saveSelectedImageAs()
    }

    @objc private func contextTogglePin() {
        togglePinSelectedEntry()
    }

    @objc private func contextDelete() {
        removeSelectedEntry()
    }

    @objc private func contextClearUnpinned() {
        flushPendingFilterIfNeeded()
        clearUnpinnedWithConfirm()
    }

    /// The export + 记录文件 toggles live at the bottom of every menu (also when
    /// no row is selected — they act on the history, not on a row).
    private func appendExportItem(to menu: NSMenu) {
        menu.addItem(.separator())
        let export = NSMenuItem(title: "导出记录为 JSON…", action: #selector(contextExport),
                                keyEquivalent: "e")
        export.keyEquivalentModifierMask = [.command, .shift]
        export.target = self
        menu.addItem(export)
        let recordFiles = NSMenuItem(title: ClipboardHistoryPrefs.recordsFiles
            ? "停止记录文件复制" : "开始记录文件复制",
            action: #selector(contextToggleRecordFiles), keyEquivalent: "")
        recordFiles.target = self
        menu.addItem(recordFiles)
        let copyFiles = NSMenuItem(title: ClipboardHistoryPrefs.exportCopiesFiles
            ? "导出时附带文件副本" : "导出时只写路径",
            action: #selector(contextToggleExportCopiesFiles), keyEquivalent: "")
        copyFiles.state = ClipboardHistoryPrefs.exportCopiesFiles ? .on : .off
        copyFiles.target = self
        menu.addItem(copyFiles)
    }

    @objc private func contextExport() {
        exportHistory()
    }

    @objc private func contextToggleRecordFiles() {
        ClipboardHistoryPrefs.recordsFiles.toggle()
        CaptureToast.shared.show(ClipboardHistoryPrefs.recordsFiles
                                 ? "已开始记录 Finder 的文件复制"
                                 : "已停止记录文件复制（文本与图片仍会记录）",
                                 symbol: ClipboardHistoryPrefs.recordsFiles
                                     ? "doc.on.doc" : "doc.on.doc.fill")
    }

    @objc private func contextToggleExportCopiesFiles() {
        ClipboardHistoryPrefs.exportCopiesFiles.toggle()
        CaptureToast.shared.show(ClipboardHistoryPrefs.exportCopiesFiles
                                 ? "导出时会把文件副本一起写到 JSON 旁边"
                                 : "导出只写路径与元数据，不复制文件",
                                 symbol: "arrow.down.doc")
    }

    @objc private func contextRevealFiles() {
        guard let entry = contextEntry() else { return }
        ClipboardHistoryService.shared.reveal(entry: entry)
    }

    @objc private func contextCopyFilePaths() {
        guard let entry = contextEntry() else { return }
        let records = ClipboardHistoryService.shared.files(for: entry)
        guard !records.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(records.map(\.path).joined(separator: "\n"), forType: .string)
        CaptureToast.shared.show("已复制 \(records.count) 个路径", symbol: "doc.on.clipboard")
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

extension ClipboardHistoryPanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        scheduleRebuildRows()
    }

    /// The field editor is the real first responder — Return / arrows / esc go
    /// through the command selector, exactly as in the launcher.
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

extension ClipboardHistoryPanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard row < filtered.count else { return nil }
        let cell = (tableView.makeView(withIdentifier: ClipboardHistoryCell.reuseIdentifier,
                                       owner: self) as? ClipboardHistoryCell)
            ?? ClipboardHistoryCell(frame: .zero)
        cell.configure(entry: filtered[row],
                       thumbnailProvider: ClipboardHistoryService.shared.thumbnail(for:),
                       fileIconProvider: ClipboardFileIcons.shared.icon(for:),
                       relativeFormatter: Self.relativeFormatter)
        return cell
    }
}

extension ClipboardHistoryPanelController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        let clicked = tableView.clickedRow
        if clicked >= 0, clicked < filtered.count {
            selectedIndex = clicked
            applySelection()
        }
        menu.removeAllItems()
        guard selectedIndex >= 0, selectedIndex < filtered.count else {
            appendExportItem(to: menu)
            return
        }
        let entry = filtered[selectedIndex]
        let isText: Bool
        let isImage: Bool
        let isFile: Bool
        switch entry.kind {
        case .text: isText = true; isImage = false; isFile = false
        case .image: isText = false; isImage = true; isFile = false
        case .files: isText = false; isImage = false; isFile = true
        }
        menu.addItem(withTitle: "粘贴", action: #selector(contextPaste), keyEquivalent: "").target = self
        menu.addItem(withTitle: "仅复制", action: #selector(contextCopy), keyEquivalent: "").target = self
        let plain = NSMenuItem(title: "粘贴为纯文本", action: #selector(contextPastePlainText),
                               keyEquivalent: "")
        plain.target = self
        plain.isEnabled = isText
        menu.addItem(plain)
        if isImage {
            let save = NSMenuItem(title: "图片另存为…", action: #selector(contextSaveImage),
                                  keyEquivalent: "s")
            save.target = self
            menu.addItem(save)
        }
        if isFile {
            let reveal = NSMenuItem(title: "在 Finder 中显示",
                                    action: #selector(contextRevealFiles), keyEquivalent: "")
            reveal.target = self
            menu.addItem(reveal)
            let paths = NSMenuItem(title: "复制文件路径",
                                   action: #selector(contextCopyFilePaths), keyEquivalent: "")
            paths.target = self
            menu.addItem(paths)
        }
        appendExportItem(to: menu)
        menu.addItem(.separator())
        let pin = NSMenuItem(title: entry.isPinned ? "取消固定" : "固定",
                             action: #selector(contextTogglePin), keyEquivalent: "p")
        pin.target = self
        menu.addItem(pin)
        let delete = NSMenuItem(title: "删除", action: #selector(contextDelete),
                                keyEquivalent: "\u{8}")
        delete.keyEquivalentModifierMask = [.option]
        delete.target = self
        menu.addItem(delete)
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "清空未固定项…", action: #selector(contextClearUnpinned),
                               keyEquivalent: "\u{8}")
        clear.keyEquivalentModifierMask = [.command, .shift]
        clear.target = self
        clear.isEnabled = allEntries.contains { !$0.isPinned }
        menu.addItem(clear)
    }
}

/// One reusable history row: thumbnail / symbol + preview + relative time,
/// laid out exactly once.
private final class ClipboardHistoryCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("clipboardHistoryCell")

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(entry: ClipboardEntry,
                   thumbnailProvider: (ClipboardEntry) -> NSImage?,
                   fileIconProvider: (String) -> NSImage?,
                   relativeFormatter: RelativeDateTimeFormatter) {
        let relative = relativeFormatter.localizedString(for: entry.date, relativeTo: Date())
        // A pinned row says so in its subtitle — the pin glyph is the icon for
        // text entries, which would otherwise look like any other document.
        let pinPrefix = entry.isPinned ? "已固定 · " : ""
        switch entry.kind {
        case .text(let text):
            iconView.image = NSImage(systemSymbolName: entry.isPinned ? "pin.fill" : "doc.on.doc",
                                     accessibilityDescription: "文本")
            iconView.contentTintColor = entry.isPinned ? Theme.accent : nil
            titleLabel.stringValue = text.replacingOccurrences(of: "\n", with: " ")
            detailLabel.stringValue = "\(pinPrefix)\(relative) · \(text.count) 字符"
        case .image(_, let width, let height):
            iconView.image = thumbnailProvider(entry)
                ?? NSImage(systemSymbolName: "photo", accessibilityDescription: "图片")
            iconView.contentTintColor = nil
            titleLabel.stringValue = "\(entry.isPinned ? "📌 " : "")图片 · \(width)×\(height)"
            detailLabel.stringValue = "\(pinPrefix)\(relative)"
        case .files(let records):
            let first = records.first
            iconView.image = first.flatMap { fileIconProvider($0.path) }
                ?? NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "文件")
            iconView.contentTintColor = nil
            if records.count == 1, let record = first {
                titleLabel.stringValue = "\(entry.isPinned ? "📌 " : "")\(record.displayName)"
            } else {
                let names = first.map(\.displayName) ?? ""
                titleLabel.stringValue = "\(entry.isPinned ? "📌 " : "")\(names) 等 \(records.count) 个项目"
            }
            // A moved/deleted source is worth stating: pasting it back would fail.
            let missing = records.filter { !FileManager.default.fileExists(atPath: $0.path) }.count
            let total = records.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
            let measured = records.contains { $0.size != nil }
            var parts: [String] = []
            if measured, total > 0 { parts.append(ClipboardFormat.size(total)) }
            parts.append(relative)
            if missing > 0 { parts.append("\(missing) 个已不存在") }
            detailLabel.stringValue = "\(pinPrefix)" + parts.joined(separator: " · ")
            if missing > 0 { iconView.contentTintColor = .systemRed }
        }
    }
}

/// Borderless panels cannot become key by default — without key status the
/// search field never receives keystrokes.
private final class ClipboardHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
