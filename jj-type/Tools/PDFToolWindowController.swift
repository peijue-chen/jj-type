//
//  PDFToolWindowController.swift
//  jj-type
//
//  PDF 工具箱 window: file/folder list on the left (list order == merge order),
//  an operation picker across the top, per-operation options + output directory +
//  result list on the right, execute/cancel/progress in the footer.
//
//  Mirrors the DevToolWindowController discipline: `.floating`, explicit frame
//  persistence, and BOTH close paths (closeAndRelease and
//  windowWillClose) clear every piece of state, after which `onClosed` lets the
//  owner drop the controller entirely.
//
//  All PDF work runs off the main actor inside `Task.detached` through
//  `PDFToolbox`; progress arrives through a `@Sendable` hook that hops back with
//  `Task { @MainActor }` — never MainActor.assumeIsolated (it traps on macOS 26
//  in this project). Document passwords live in `passwords` only: never
//  UserDefaults, never Keychain, cleared on close.
//

import AppKit
import UniformTypeIdentifiers

/// One entry of the input list. Page count / size arrive asynchronously from
/// `PDFToolbox.describe`, so they start out nil and fill in.
@MainActor
private struct PDFToolRow {
    let url: URL
    var pageCount: Int?
    var byteSize: Int64 = 0
    var needsPassword = false
    var failure: String = ""
    var hasTextLayer = true

    var detailText: String {
        if !failure.isEmpty { return failure }
        let pages = pageCount.map { "\($0) 页" } ?? "读取中…"
        let size = byteSize > 0 ? PDFToolFormat.size(byteSize) : "—"
        let scan = hasTextLayer ? "" : " · 无文字层"
        return "\(pages) · \(size)\(scan)"
    }
}

@MainActor
final class PDFToolWindowController: NSWindowController, NSWindowDelegate {
    /// Explicit frame persistence (same approach as the ⌥J tool window).
    private static let frameKey = "jjtype.pdf.frame"
    /// Last user-chosen output directory ("" = automatic).
    private static let outputDirectoryKey = "jjtype.pdf.outputDirectory"
    /// Remembered operation + options.
    private static let optionsKey = "jjtype.pdf.options"

    /// Fired when the window closes so the owner can nil the whole controller.
    var onClosed: (() -> Void)?

    // MARK: Views — input card
    private let tableView = NSTableView()
    private let tableScroll = NSScrollView()
    private let dropView = PDFToolDropView()
    private let addButton = Theme.button("添加 PDF…", symbol: "plus")
    private let removeButton = Theme.button("移除选中", symbol: "minus")
    private let upButton = Theme.iconButton(symbol: "chevron.up", toolTip: "上移（合并顺序）")
    private let downButton = Theme.iconButton(symbol: "chevron.down", toolTip: "下移（合并顺序）")
    private let passwordButton = Theme.button("密码…", symbol: "key.horizontal")
    private let countLabel = NSTextField(labelWithString: "0 个文件")

    // MARK: Views — operation area
    private let operationControl = NSSegmentedControl(
        labels: PDFToolOperation.allCases.map(\.segmentTitle),
        trackingMode: .selectOne, target: nil, action: nil)
    private let pageRangeField = NSTextField()
    private let pageRangeHint = Theme.hint("")
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scalePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let rotationPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let outputNameField = NSTextField()
    private let operationExplanation = Theme.hint("")
    private let pageRangeRow = NSStackView()
    private let imageRow = NSStackView()
    private let rotationRow = NSStackView()
    private let outputNameRow = NSStackView()

    // MARK: Views — output card
    private let pathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = Theme.button("选择…", symbol: "folder")
    private let autoFolderButton = Theme.button("恢复自动", symbol: "arrow.uturn.backward")
    private let outputRow = NSStackView()

    // MARK: Views — result card
    private let resultTextView = NSTextView(usingTextLayoutManager: true)
    private let revealButton = Theme.button("在 Finder 中显示", symbol: "folder")
    private let copyTextButton = Theme.button("复制文字", symbol: "doc.on.doc")
    private let resultActions = NSStackView()

    // MARK: Views — footer
    private let runButton = Theme.primaryButton("执行", symbol: "play.fill")
    private let cancelButton = Theme.button("取消", symbol: "xmark")
    private let progressBar = NSProgressIndicator()
    private let stepLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")

    private weak var optionsCard: CardView?

    // MARK: State
    private var rows: [PDFToolRow] = []
    /// standardized path → password. Window-only, never persisted, cleared on close.
    private var passwords: [String: String] = [:]
    private var options = PDFToolOptions()
    /// Auto output directory, derived from the first source file + timestamp.
    private var autoDirectory: URL?
    private var runTask: Task<Void, Never>?
    private var runWorker: Task<PDFToolOutcome, Never>?
    private var expandWorker: Task<[URL], Never>?
    private var infoWorker: Task<[PDFToolFileReport], Never>?
    // "Latest wins" tokens for the detached workers. `Task` cannot be compared
    // with `===` in this toolchain (its generic parameter is not class-
    // constrained), so every worker captures its generation and the completion
    // checks that against the stored counter instead of the task handle.
    private var expandGeneration: UInt64 = 0
    private var infoGeneration: UInt64 = 0
    private var runGeneration: UInt64 = 0
    private var isRunning = false
    private var lastOutputs: [URL] = []
    private var lastDirectory: URL?

    // MARK: - Init

    convenience init() {
        let content = PDFToolContentView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType PDF 工具箱"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // Same level as the translation window: the document the user is
        // reading can cover the tool again; ⌥F's show(files:) activates the
        // app to raise it. The window stays on the Space it was opened on
        // (same rule as ⌥J and the API window).
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.minSize = NSSize(width: 880, height: 620)
        self.init(window: window)
        // Explicit: a programmatic window has no delegate, and the red close
        // button must reach windowWillClose so the controller is released there.
        window.delegate = self
        window.contentViewController = NSViewController()
        window.contentViewController?.view = content
        content.controller = self
        buildLayout(in: content)
        restoreOptions()
        applyOperation()
        updatePathLabel()

        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 50, savedRect.height > 50 {
            window.setFrame(savedRect, display: false)
        } else {
            window.center()
        }
        Self.clampFrameToVisibleScreen(window)
        // Frames are saved through a MainActor hop: a notification block is
        // nonisolated, and MainActor.assumeIsolated inside one traps here.
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                               object: window, queue: .main) { [weak self] _ in
            let owner = self
            Task { @MainActor in owner?.saveFrame() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                               object: window, queue: .main) { [weak self] _ in
            let owner = self
            Task { @MainActor in owner?.saveFrame() }
        }
        refreshRunState()
    }

    // MARK: - Public API

    /// Opens the window with an empty list.
    func present() {
        show(files: [])
    }

    /// Opens the window with files pre-attached (drag onto the app, "open with",
    /// or any entry point that already resolved URLs).
    func show(files: [URL]) {
        showWindow(nil)
        // Activate FIRST so the key-window promotion sticks over other apps.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if !files.isEmpty { add(urls: files) }
        refreshRunState()
    }

    /// Single explicit close path (Esc / ⌘W): stop the workers, clear the list,
    /// passwords and result text, then hide and hand ownership back.
    func closeAndRelease() {
        releaseHeavyState()
        window?.orderOut(nil)
        onClosed?()
    }

    /// Red close-button path: NSWindowController is the window's default
    /// delegate, so performClose lands here. The drop is deferred off the close
    /// call stack (releasing inside windowWillClose recurses into the machinery).
    @objc func windowWillClose(_ notification: Notification) {
        releaseHeavyState()
        DispatchQueue.main.async { [weak self] in self?.onClosed?() }
    }

    private func releaseHeavyState() {
        cancelRunning()
        expandWorker?.cancel()
        expandWorker = nil
        infoWorker?.cancel()
        infoWorker = nil
        rows.removeAll()
        passwords.removeAll()
        tableView.reloadData()
        resultTextView.string = ""
        statusLabel.stringValue = ""
        stepLabel.stringValue = ""
        autoDirectory = nil
        lastOutputs = []
        lastDirectory = nil
        isRunning = false
        progressBar.doubleValue = 0
        revealButton.isHidden = true
        copyTextButton.isHidden = true
        cancelButton.isHidden = true
    }

    // MARK: - Layout

    private func buildLayout(in view: NSView) {
        // The segmented row spans the window: 8 Chinese labels do not fit in the
        // right column, which is why it sits above both columns.
        operationControl.segmentStyle = .rounded
        operationControl.selectedSegment = 0
        operationControl.target = self
        operationControl.action = #selector(operationChanged)
        operationControl.translatesAutoresizingMaskIntoConstraints = false

        buildTable()
        buildOptionRows()
        buildOutputRows()

        let input = Theme.card()
        let inputHeader = makeHeader(symbol: "doc.on.doc", title: "输入",
                                     subtitle: "拖入 PDF 文件或文件夹，列表顺序即合并顺序")
        let inputButtons = makeButtonRow()
        input.content.addArrangedSubview(inputHeader)
        input.content.addArrangedSubview(dropView)
        input.content.addArrangedSubview(tableScroll)
        input.content.addArrangedSubview(inputButtons)
        dropView.onDrop = { [weak self] urls in self?.add(urls: urls) }
        dropView.onPick = { [weak self] in self?.chooseFiles() }

        let optionsPanel = Theme.card()
        optionsCard = optionsPanel
        optionsPanel.content.addArrangedSubview(Theme.sectionHeader("选项"))
        optionsPanel.content.addArrangedSubview(pageRangeRow)
        optionsPanel.content.addArrangedSubview(pageRangeHint)
        optionsPanel.content.addArrangedSubview(imageRow)
        optionsPanel.content.addArrangedSubview(rotationRow)
        optionsPanel.content.addArrangedSubview(outputNameRow)
        optionsPanel.content.addArrangedSubview(operationExplanation)

        let output = Theme.card()
        output.content.addArrangedSubview(makeHeader(symbol: "folder", title: "输出",
                                                     subtitle: "默认写到源文件所在目录下的 JJType PDF <时间> 文件夹"))
        output.content.addArrangedSubview(outputRow)

        resultTextView.isEditable = false
        resultTextView.isSelectable = true
        resultTextView.isRichText = false
        resultTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        resultTextView.backgroundColor = .clear
        resultTextView.drawsBackground = false
        resultTextView.textContainerInset = NSSize(width: 6, height: 6)
        let resultScroll = makeRoundedScroll(for: resultTextView)
        resultActions.orientation = .horizontal
        resultActions.spacing = 8
        resultActions.translatesAutoresizingMaskIntoConstraints = false
        resultActions.addArrangedSubview(revealButton)
        resultActions.addArrangedSubview(copyTextButton)
        revealButton.isHidden = true
        copyTextButton.isHidden = true
        let result = Theme.card()
        result.content.addArrangedSubview(Theme.sectionHeader("结果"))
        result.content.addArrangedSubview(resultScroll)
        result.content.addArrangedSubview(resultActions)

        // Footer
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.controlSize = .small
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        stepLabel.font = Theme.caption()
        stepLabel.textColor = .secondaryLabelColor
        stepLabel.lineBreakMode = .byTruncatingTail
        stepLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = Theme.body()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        let progressColumn = NSStackView(views: [progressBar, stepLabel])
        progressColumn.orientation = .vertical
        progressColumn.alignment = .leading
        progressColumn.spacing = 2
        progressColumn.translatesAutoresizingMaskIntoConstraints = false
        progressBar.widthAnchor.constraint(equalToConstant: 220).isActive = true
        stepLabel.widthAnchor.constraint(lessThanOrEqualTo: progressBar.widthAnchor).isActive = true
        let footerRow = NSStackView(views: [runButton, cancelButton, progressColumn, statusLabel])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        let footer = Theme.card()
        footer.content.addArrangedSubview(footerRow)
        cancelButton.isHidden = true

        let rightStack = NSStackView(views: [optionsPanel, output, result])
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 14
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        // Extra window height lands on the result list, nowhere else.
        rightStack.setContentHuggingPriority(.init(1), for: .vertical)
        result.setContentHuggingPriority(.init(1), for: .vertical)
        resultScroll.setContentHuggingPriority(.init(1), for: .vertical)
        tableScroll.setContentHuggingPriority(.init(1), for: .vertical)
        for fixed in [inputHeader, inputButtons] {
            fixed.setContentHuggingPriority(.defaultHigh, for: .vertical)
        }

        let inset: CGFloat = 16
        let inner = Theme.cardPadding * 2
        view.addSubview(operationControl)
        view.addSubview(input)
        view.addSubview(rightStack)
        view.addSubview(footer)
        NSLayoutConstraint.activate([
            operationControl.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            operationControl.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            operationControl.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),

            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            footerRow.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -inner),
            footer.topAnchor.constraint(greaterThanOrEqualTo: operationControl.bottomAnchor,
                                        constant: 200),

            input.topAnchor.constraint(equalTo: operationControl.bottomAnchor, constant: 10),
            input.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            input.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -14),
            input.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.43),
            input.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),

            rightStack.topAnchor.constraint(equalTo: operationControl.bottomAnchor, constant: 10),
            rightStack.leadingAnchor.constraint(equalTo: input.trailingAnchor, constant: 14),
            rightStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            rightStack.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -14),

            // Rows must not be wider than their card, or the card grows instead.
            inputHeader.widthAnchor.constraint(equalTo: input.widthAnchor, constant: -inner),
            dropView.widthAnchor.constraint(equalTo: input.widthAnchor, constant: -inner),
            dropView.heightAnchor.constraint(equalToConstant: 62),
            tableScroll.widthAnchor.constraint(equalTo: input.widthAnchor, constant: -inner),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 130),
            inputButtons.widthAnchor.constraint(lessThanOrEqualTo: input.widthAnchor,
                                                constant: -inner),

            optionsPanel.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            output.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            result.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            pageRangeRow.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor, constant: -inner),
            pageRangeHint.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor, constant: -inner),
            imageRow.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor, constant: -inner),
            rotationRow.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor, constant: -inner),
            outputNameRow.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor, constant: -inner),
            operationExplanation.widthAnchor.constraint(equalTo: optionsPanel.widthAnchor,
                                                        constant: -inner),
            outputRow.widthAnchor.constraint(equalTo: output.widthAnchor, constant: -inner),
            resultScroll.widthAnchor.constraint(equalTo: result.widthAnchor, constant: -inner),
            resultScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            resultActions.widthAnchor.constraint(lessThanOrEqualTo: result.widthAnchor,
                                                 constant: -inner),
        ])
    }

    private func makeHeader(symbol: String, title: String, subtitle: String) -> NSView {
        let tile = IconTileView(symbol: symbol, side: 26, colors: [Theme.accentDeep, Theme.accent])
        let titleField = Theme.sectionHeader(title)
        let subtitleField = Theme.hint(subtitle)
        subtitleField.maximumNumberOfLines = 1
        subtitleField.lineBreakMode = .byTruncatingTail
        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        let row = NSStackView(views: [tile, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func buildTable() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("pdfRow"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.usesAutomaticRowHeights = true
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.menu = makeRowMenu()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.borderType = .noBorder
        tableScroll.wantsLayer = true
        tableScroll.layer?.cornerRadius = 6
        tableScroll.layer?.borderWidth = 1
        tableScroll.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
    }

    private func makeButtonRow() -> NSView {
        countLabel.font = Theme.caption()
        countLabel.textColor = .secondaryLabelColor
        countLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [addButton, removeButton, upButton, downButton,
                                      passwordButton, spacer, countLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addButton.target = self
        addButton.action = #selector(addClicked)
        removeButton.target = self
        removeButton.action = #selector(removeClicked)
        upButton.target = self
        upButton.action = #selector(moveUpClicked)
        downButton.target = self
        downButton.action = #selector(moveDownClicked)
        passwordButton.target = self
        passwordButton.action = #selector(passwordClicked)
        for control in [addButton, removeButton, passwordButton] {
            control.controlSize = .small
            control.font = .systemFont(ofSize: 12)
        }
        return row
    }

    private func makeRowMenu() -> NSMenu {
        let menu = NSMenu()
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealSelected),
                                keyEquivalent: "")
        reveal.target = self
        let remove = NSMenuItem(title: "从列表移除", action: #selector(removeClicked), keyEquivalent: "")
        remove.target = self
        menu.addItem(reveal)
        menu.addItem(remove)
        return menu
    }

    private func buildOptionRows() {
        pageRangeField.placeholderString = "例如 1-3,5,8-（留空 = 全部页）"
        pageRangeField.font = Theme.mono()
        pageRangeField.delegate = self
        pageRangeField.setContentHuggingPriority(.init(1), for: .horizontal)

        pageRangeHint.maximumNumberOfLines = 2
        pageRangeHint.lineBreakMode = .byWordWrapping

        formatPopup.addItems(withTitles: PDFImageFormat.allCases.map(\.title))
        formatPopup.controlSize = .small
        scalePopup.addItems(withTitles: PDFToolOptions.allowedScales.map { "\($0)×" })
        scalePopup.controlSize = .small
        rotationPopup.addItems(withTitles: PDFToolOptions.allowedRotations.map { "\($0)°" })
        rotationPopup.controlSize = .small
        for popup in [formatPopup, scalePopup, rotationPopup] {
            popup.target = self
            popup.action = #selector(optionChanged)
        }

        outputNameField.placeholderString = "合并结果"
        outputNameField.font = Theme.body()
        outputNameField.delegate = self
        outputNameField.setContentHuggingPriority(.init(1), for: .horizontal)

        operationExplanation.maximumNumberOfLines = 2
        operationExplanation.lineBreakMode = .byWordWrapping

        configureRow(pageRangeRow, views: [Theme.formLabel("页范围"), pageRangeField])
        configureRow(imageRow, views: [Theme.formLabel("格式"), formatPopup,
                                       Theme.formLabel("倍率"), scalePopup])
        configureRow(rotationRow, views: [Theme.formLabel("角度"), rotationPopup])
        configureRow(outputNameRow, views: [Theme.formLabel("输出名"), outputNameField])
    }

    /// Fixed-width right-aligned label in front of the control, so every option
    /// row keeps the same left edge (an NSGridView divided its slack instead).
    private func configureRow(_ row: NSStackView, views: [NSView]) {
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        views.forEach { row.addArrangedSubview($0) }
        for view in views {
            guard let label = view as? NSTextField, label.alignment == .right else { continue }
            label.widthAnchor.constraint(equalToConstant: 46).isActive = true
        }
    }

    private func buildOutputRows() {
        pathLabel.font = Theme.mono()
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        chooseFolderButton.target = self
        chooseFolderButton.action = #selector(chooseFolderClicked)
        chooseFolderButton.controlSize = .small
        chooseFolderButton.font = .systemFont(ofSize: 12)
        chooseFolderButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        autoFolderButton.target = self
        autoFolderButton.action = #selector(resetFolderClicked)
        autoFolderButton.controlSize = .small
        autoFolderButton.font = .systemFont(ofSize: 12)
        autoFolderButton.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        outputRow.orientation = .horizontal
        outputRow.alignment = .centerY
        outputRow.spacing = 8
        outputRow.translatesAutoresizingMaskIntoConstraints = false
        outputRow.addArrangedSubview(pathLabel)
        outputRow.addArrangedSubview(autoFolderButton)
        outputRow.addArrangedSubview(chooseFolderButton)

        runButton.target = self
        runButton.action = #selector(runClicked)
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        revealButton.controlSize = .small
        revealButton.font = .systemFont(ofSize: 12)
        copyTextButton.target = self
        copyTextButton.action = #selector(copyTextClicked)
        copyTextButton.controlSize = .small
        copyTextButton.font = .systemFont(ofSize: 12)
    }

    private func makeRoundedScroll(for document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    /// Multiline labels need an explicit wrap width or they lay out as one long
    /// line and get clipped by the card.
    func syncWrappingWidths() {
        guard let width = optionsCard?.frame.width else { return }
        let usable = width - Theme.cardPadding * 2
        guard usable > 60 else { return }
        for label in [operationExplanation, pageRangeHint] {
            if abs(label.preferredMaxLayoutWidth - usable) > 1 {
                label.preferredMaxLayoutWidth = usable
            }
        }
    }

    // MARK: - Operation switching

    private var selectedOperation: PDFToolOperation {
        let index = operationControl.selectedSegment
        guard index >= 0, index < PDFToolOperation.allCases.count else { return .merge }
        return PDFToolOperation.allCases[index]
    }

    @objc private func operationChanged() {
        applyOperation()
        saveOptions()
        refreshRunState()
    }

    /// Options rows appear only for the operations that read them.
    private func applyOperation() {
        let operation = selectedOperation
        pageRangeRow.isHidden = !operation.usesPageRange
        pageRangeHint.isHidden = !operation.usesPageRange
        imageRow.isHidden = !operation.usesImageOptions
        rotationRow.isHidden = !operation.usesRotation
        outputNameRow.isHidden = !operation.usesOutputName
        operationExplanation.stringValue = operation.explanation
        runButton.title = operation.primaryTitle
        updatePageRangeHint()
        window?.contentView?.needsLayout = true
    }

    @objc private func optionChanged() {
        saveOptions()
    }

    /// Live parse feedback: the engine's page-range parser is pure and cheap, so
    /// the field validates itself instead of waiting for a failed run.
    private func updatePageRangeHint() {
        let operation = selectedOperation
        guard operation.usesPageRange else {
            pageRangeHint.stringValue = ""
            return
        }
        let text = pageRangeField.stringValue.trimmingCharacters(in: .whitespaces)
        let total = rows.first?.pageCount ?? 0
        guard !text.isEmpty else {
            pageRangeHint.stringValue = operation.pageRangeIsRequired
                ? "必填：写下要删除的页，例如 1-3 或 5。"
                : "留空表示处理全部页面；支持 1-3,5,8- 写法（「8-」到最后一页）。"
            pageRangeHint.textColor = .secondaryLabelColor
            return
        }
        guard total > 0 else {
            pageRangeHint.stringValue = "格式 1-3,5,8-，逗号分隔，可含空格。"
            pageRangeHint.textColor = .secondaryLabelColor
            return
        }
        if let indices = PDFToolbox.pageIndices(text, pageCount: total) {
            pageRangeHint.stringValue = "已选中 \(indices.count) 页（共 \(total) 页）。"
            pageRangeHint.textColor = .secondaryLabelColor
        } else {
            pageRangeHint.stringValue = "页范围无法识别，请使用 1-3,5,8- 这样的写法。"
            pageRangeHint.textColor = .systemRed
        }
    }

    // MARK: - File list

    private func add(urls: [URL]) {
        guard !urls.isEmpty else { return }
        // Folder expansion walks the disk, so it runs off the main actor.
        weak var controller = self
        let worker = Task.detached(priority: .userInitiated) {
            PDFToolbox.pdfURLs(expanding: urls)
        }
        expandWorker?.cancel()
        expandWorker = worker
        expandGeneration += 1
        let generation = expandGeneration
        Task { @MainActor in
            let found = await worker.value
            guard controller?.expandGeneration == generation, !worker.isCancelled else { return }
            controller?.expandWorker = nil
            controller?.insert(found)
        }
    }

    private func insert(_ urls: [URL]) {
        guard !urls.isEmpty else {
            showFailure("没有找到 PDF 文件（支持 .pdf 文件与包含 PDF 的文件夹）。")
            return
        }
        let existing = Set(rows.map(\.url.path))
        var added = 0
        for url in urls where !existing.contains(url.path) {
            rows.append(PDFToolRow(url: url))
            added += 1
        }
        tableView.reloadData()
        autoDirectory = nil
        updatePathLabel()
        updatePageRangeHint()
        refreshRunState()
        if added > 0 {
            showStatus("已添加 \(added) 个文件", color: .secondaryLabelColor)
        } else {
            showStatus("这些文件已在列表中", color: .secondaryLabelColor)
        }
        refreshInfo(for: rows.map(\.url))
    }

    private func refreshInfo(for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let passwords = self.passwords
        weak var controller = self
        infoWorker?.cancel()
        let worker = Task.detached(priority: .userInitiated) {
            PDFToolbox.describe(urls: urls, passwords: passwords)
        }
        infoWorker = worker
        infoGeneration += 1
        let generation = infoGeneration
        Task { @MainActor in
            let reports = await worker.value
            guard controller?.infoGeneration == generation, !worker.isCancelled else { return }
            controller?.infoWorker = nil
            controller?.apply(reports: reports)
        }
    }

    private func apply(reports: [PDFToolFileReport]) {
        var byPath: [String: PDFToolFileReport] = [:]
        for report in reports { byPath[report.path] = report }
        for index in rows.indices {
            let key = rows[index].url.standardizedFileURL.path
            guard let report = byPath[key] else { continue }
            rows[index].pageCount = report.isUsable ? report.pageCount : nil
            rows[index].byteSize = report.byteSize
            rows[index].needsPassword = report.needsPassword
            rows[index].failure = report.failure
            rows[index].hasTextLayer = report.hasTextLayer
        }
        tableView.reloadData()
        updatePageRangeHint()
        refreshRunState()
    }

    private func selectedRowIndex() -> Int? {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count else { return nil }
        return row
    }

    @objc private func addClicked() { chooseFiles() }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择 PDF"
        panel.message = "可选择多个 PDF 文件，或包含 PDF 的文件夹"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.pdf, .folder]
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }

    @objc private func removeClicked() {
        guard let index = selectedRowIndex() else {
            showFailure("请先在列表里选中一个文件。")
            return
        }
        let removed = rows.remove(at: index)
        passwords.removeValue(forKey: removed.url.standardizedFileURL.path)
        tableView.reloadData()
        autoDirectory = nil
        updatePathLabel()
        updatePageRangeHint()
        refreshRunState()
        showStatus("已移除「\(removed.url.lastPathComponent)」", color: .secondaryLabelColor)
    }

    @objc private func moveUpClicked() { moveSelected(by: -1) }
    @objc private func moveDownClicked() { moveSelected(by: 1) }

    private func moveSelected(by delta: Int) {
        guard let from = selectedRowIndex() else { return }
        let to = from + delta
        guard to >= 0, to < rows.count else { return }
        rows.swapAt(from, to)
        tableView.moveRow(at: from, to: to)
        // `false` = replace the selection, so only the moved row stays lit.
        tableView.selectRowIndexes(IndexSet(integer: to), byExtendingSelection: false)
        refreshRunState()
    }

    @objc private func rowDoubleClicked() {
        guard let index = selectedRowIndex(), rows[index].needsPassword else { return }
        promptPassword(for: rows[index])
    }

    @objc private func revealSelected() {
        guard let index = selectedRowIndex() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([rows[index].url])
    }

    /// Password prompt for a locked file. The value stays in this window only
    /// (no UserDefaults, no Keychain) and is dropped by `releaseHeavyState`.
    @objc private func passwordClicked() {
        guard let index = selectedRowIndex() else {
            showFailure("请先在列表里选中一个文件（加密文件会标为「已加密」）。")
            return
        }
        guard rows[index].needsPassword || !rows[index].failure.isEmpty else {
            showStatus("这个文件不需要密码。", color: .secondaryLabelColor)
            return
        }
        promptPassword(for: rows[index])
    }

    private func promptPassword(for row: PDFToolRow) {
        let alert = NSAlert()
        alert.messageText = "该 PDF 需要密码"
        alert.informativeText = "「\(row.url.lastPathComponent)」已加密。密码只保存在当前窗口，"
            + "不会写入设置或钥匙串，关闭窗口即清除。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "文档打开密码"
        let fieldRow = NSStackView(views: [Theme.formLabel("密码"), field])
        fieldRow.orientation = .horizontal
        fieldRow.spacing = 8
        alert.accessoryView = fieldRow
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        passwords[row.url.standardizedFileURL.path] = field.stringValue
        refreshInfo(for: [row.url])
    }

    // MARK: - Output directory

    private var customOutputDirectory: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: Self.outputDirectoryKey),
                  !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set { UserDefaults.standard.set(newValue?.path ?? "", forKey: Self.outputDirectoryKey) }
    }

    private func effectiveOutputDirectory() -> URL {
        if let custom = customOutputDirectory { return custom }
        let computed = autoDirectory
            ?? PDFToolbox.defaultOutputDirectory(for: rows.map(\.url), now: Date())
        autoDirectory = computed
        return computed
    }

    private func updatePathLabel() {
        if let custom = customOutputDirectory {
            pathLabel.stringValue = custom.path
            pathLabel.toolTip = custom.path
            pathLabel.textColor = .labelColor
            autoFolderButton.isHidden = false
        } else {
            let directory = autoDirectory
                ?? PDFToolbox.defaultOutputDirectory(for: rows.map(\.url))
            pathLabel.stringValue = "自动 · \(directory.lastPathComponent)"
                + "（位于 \(directory.deletingLastPathComponent().path)）"
            pathLabel.toolTip = directory.path
            pathLabel.textColor = .secondaryLabelColor
            autoFolderButton.isHidden = true
        }
    }

    @objc private func chooseFolderClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择输出目录"
        panel.prompt = "使用这个目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        customOutputDirectory = url
        updatePathLabel()
        showStatus("输出目录已记住，下次打开仍然使用。", color: .secondaryLabelColor)
    }

    @objc private func resetFolderClicked() {
        customOutputDirectory = nil
        autoDirectory = nil
        updatePathLabel()
    }

    // MARK: - Execution

    @objc private func runClicked() {
        let operation = selectedOperation
        guard !rows.isEmpty else {
            showFailure("请先添加至少一个 PDF 文件。")
            return
        }
        if operation.needsMultipleInputs, rows.count < 2 {
            showFailure("合并需要至少两个 PDF 文件。")
            return
        }
        if operation.writesFiles, customOutputDirectory == nil {
            // Recomputed per run: sources may have moved since they were added.
            autoDirectory = PDFToolbox.defaultOutputDirectory(for: rows.map(\.url), now: Date())
            updatePathLabel()
        }
        // Everything the detached worker needs is copied into locals FIRST — the
        // worker must never read MainActor state.
        let inputs = rows.map(\.url)
        let directory = effectiveOutputDirectory()
        let settings = currentOptions()
        let passwords = self.passwords

        cancelRunning()
        isRunning = true
        resultTextView.string = ""
        revealButton.isHidden = true
        copyTextButton.isHidden = true
        setRunningUI(true)
        showStatus("\(operation.segmentTitle)进行中…", color: .secondaryLabelColor)
        progressBar.doubleValue = 0
        stepLabel.stringValue = "正在读取文档…"

        weak var controller = self
        let progress: @Sendable (PDFToolProgress) -> Void = { update in
            Task { @MainActor in controller?.applyProgress(update) }
        }
        let worker = Task.detached(priority: .userInitiated) {
            PDFToolbox.run(operation: operation,
                           inputs: inputs,
                           outputDirectory: directory,
                           options: settings,
                           passwords: passwords,
                           progress: progress)
        }
        runWorker = worker
        runGeneration += 1
        let generation = runGeneration
        runTask = Task { [weak self] in
            let outcome = await worker.value
            guard let self, self.isRunning, self.runGeneration == generation else { return }
            self.isRunning = false
            self.runTask = nil
            self.runWorker = nil
            self.setRunningUI(false)
            self.present(outcome: outcome, operation: operation, directory: directory)
        }
    }

    private func currentOptions() -> PDFToolOptions {
        var options = PDFToolOptions()
        options.pageRange = pageRangeField.stringValue
        options.mergedName = outputNameField.stringValue
        options.imageFormat = PDFImageFormat.allCases[
            clampedIndex(formatPopup.indexOfSelectedItem, PDFImageFormat.allCases.count)]
        options.imageScale = PDFToolOptions.allowedScales[
            clampedIndex(scalePopup.indexOfSelectedItem, PDFToolOptions.allowedScales.count)]
        options.rotationDegrees = PDFToolOptions.allowedRotations[
            clampedIndex(rotationPopup.indexOfSelectedItem, PDFToolOptions.allowedRotations.count)]
        self.options = options
        return options
    }

    private func clampedIndex(_ index: Int, _ count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index, 0), count - 1)
    }

    private func applyProgress(_ update: PDFToolProgress) {
        guard isRunning else { return }
        progressBar.doubleValue = min(max(update.fraction, 0), 1)
        stepLabel.stringValue = update.step
    }

    private func present(outcome: PDFToolOutcome,
                         operation: PDFToolOperation,
                         directory: URL) {
        stepLabel.stringValue = ""
        if outcome.cancelled {
            progressBar.doubleValue = 0
            showStatus("已取消（已写出的文件会保留）。", color: .secondaryLabelColor)
            if let partial = outcome.result { writeResult(into: partial, operation: operation, directory: directory) }
            return
        }
        if let error = outcome.error {
            progressBar.doubleValue = 0
            if let partial = outcome.result, !partial.outputs.isEmpty {
                writeResult(into: partial, operation: operation, directory: directory)
            }
            showFailure(error)
            return
        }
        guard let result = outcome.result else {
            progressBar.doubleValue = 0
            showFailure("没有任何输出，请确认文件可读、页范围是否命中页面。")
            return
        }
        writeResult(into: result, operation: operation, directory: directory)
        progressBar.doubleValue = 1
        if operation == .inspect {
            showStatus("已读取 \(result.reports.count) 个文件的信息。", color: .systemGreen)
        } else if result.outputs.isEmpty {
            showStatus("完成，但没有生成文件（页范围可能没有命中）。", color: .systemRed)
        } else {
            showStatus("完成 · 输出 \(result.outputs.count) 项", color: .systemGreen)
        }
        refreshInfo(for: rows.map(\.url))
    }

    private func writeResult(into result: PDFToolResult, operation: PDFToolOperation, directory: URL) {
        var lines: [String] = []
        if operation == .inspect {
            lines = result.reports.map { inspectText($0) }
        } else {
            lastDirectory = result.outputs.first?.deletingLastPathComponent() ?? directory
            lines = result.outputs.map(\.path)
            if lines.count > 60 {
                lines = Array(lines.prefix(60)) + ["… 其余 \(result.outputs.count - 60) 项见输出目录"]
            }
        }
        for note in result.notes { lines.append("提示：\(note)") }
        resultTextView.string = lines.joined(separator: "\n")
        if !result.text.isEmpty {
            // Extracted text can be long; the .txt file is the real deliverable,
            // so the panel previews a bounded head of it.
            let preview = result.text.count > 4000
                ? String(result.text.prefix(4000)) + "\n…（完整内容见输出的 txt 文件）"
                : result.text
            resultTextView.string += "\n\n文字预览：\n" + preview
        }
        revealButton.isHidden = result.outputs.isEmpty
        copyTextButton.isHidden = resultTextView.string.isEmpty
        lastOutputs = result.outputs
    }

    private func inspectText(_ report: PDFToolFileReport) -> String {
        if !report.failure.isEmpty {
            return "《\(report.fileName)》 \(report.failure)"
        }
        var parts = ["《\(report.fileName)》", "\(report.pageCount) 页",
                     PDFToolFormat.size(report.byteSize)]
        parts.append(report.uniformPageSizes
            ? "尺寸一致 \(Int(report.pageWidth.rounded()))×\(Int(report.pageHeight.rounded())) pt"
            : "尺寸不一致（首页 \(Int(report.pageWidth.rounded()))×\(Int(report.pageHeight.rounded())) pt）")
        parts.append(report.encrypted ? "已加密" : "未加密")
        parts.append(report.hasTextLayer ? "有文字层" : "无文字层（疑似扫描件）")
        if !report.title.isEmpty { parts.append("标题：\(report.title)") }
        if !report.author.isEmpty { parts.append("作者：\(report.author)") }
        return parts.joined(separator: " · ")
    }

    @objc private func revealClicked() {
        var targets: [URL] = []
        if lastOutputs.count == 1 {
            targets = [lastOutputs[0]]
        } else if let directory = lastDirectory {
            targets = [directory]
        } else {
            targets = Array(lastOutputs.prefix(30))
        }
        guard !targets.isEmpty else {
            showFailure("没有可显示的输出文件。")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(targets)
    }

    @objc private func copyTextClicked() {
        let text = resultTextView.string
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showStatus("已复制结果文本。", color: .secondaryLabelColor)
    }

    @objc private func cancelClicked() {
        guard isRunning else { return }
        // The completion task still runs and lands in the cancelled branch, so
        // the UI settles exactly once.
        runWorker?.cancel()
        cancelButton.isEnabled = false
        stepLabel.stringValue = "正在取消…"
        showStatus("正在取消…（已写出的文件会保留）", color: .secondaryLabelColor)
    }

    private func cancelRunning() {
        runTask?.cancel()
        runTask = nil
        runWorker?.cancel()
        runWorker = nil
        isRunning = false
    }

    private func setRunningUI(_ running: Bool) {
        cancelButton.isHidden = !running
        cancelButton.isEnabled = running
        addButton.isEnabled = !running
        removeButton.isEnabled = !running && tableView.selectedRow >= 0
        for popup in [formatPopup, scalePopup, rotationPopup] { popup.isEnabled = !running }
        pageRangeField.isEnabled = !running
        outputNameField.isEnabled = !running
        if running {
            progressBar.isIndeterminate = false
        }
        refreshRunState()
    }

    private func refreshRunState() {
        runButton.isEnabled = !isRunning && !rows.isEmpty
        let selected = tableView.selectedRow
        removeButton.isEnabled = !isRunning && selected >= 0
        upButton.isEnabled = !isRunning && selected > 0
        downButton.isEnabled = !isRunning && selected >= 0 && selected < rows.count - 1
        passwordButton.isEnabled = !isRunning
            && (selectedRowIndex().map { rows[$0].needsPassword } ?? false)
        countLabel.stringValue = rows.isEmpty
            ? "0 个文件"
            : "\(rows.count) 个文件 · \(PDFToolFormat.size(rows.reduce(Int64(0)) { $0 + $1.byteSize }))"
    }

    private func showStatus(_ text: String, color: NSColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
    }

    /// Failures are never silent. Inline red text + a beep is used instead of an
    /// NSAlert so the user keeps the window's focus while correcting options.
    private func showFailure(_ text: String) {
        showStatus(text, color: .systemRed)
        NSSound.beep()
    }

    // MARK: - Paste

    /// ⌘V while the window is key: add PDF file URLs from the pasteboard.
    func pasteFromPasteboard() -> Bool {
        let pasteboard = NSPasteboard.general
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        var urls: [URL] = []
        for case let object as NSURL in objects {
            let standardized = (object as URL).standardizedFileURL
            guard standardized.isFileURL else { continue }
            urls.append(standardized)
        }
        guard !urls.isEmpty else {
            showFailure("剪贴板里没有文件（先在 Finder 里复制 PDF）。")
            return false
        }
        add(urls: urls)
        return true
    }

    // MARK: - Persistence

    private func saveOptions() {
        let settings = currentOptions()
        var payload: [String: Any] = [:]
        if let data = try? JSONEncoder().encode(settings),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = object
        }
        let index = operationControl.selectedSegment
        if index >= 0, index < PDFToolOperation.allCases.count {
            payload["operation"] = PDFToolOperation.allCases[index].rawValue
        }
        UserDefaults.standard.set(payload, forKey: Self.optionsKey)
    }

    private func restoreOptions() {
        if let payload = UserDefaults.standard.dictionary(forKey: Self.optionsKey) {
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let decoded = try? JSONDecoder().decode(PDFToolOptions.self, from: data) {
                options = decoded
            }
            if let raw = payload["operation"] as? String,
               let operation = PDFToolOperation(rawValue: raw),
               let index = PDFToolOperation.allCases.firstIndex(of: operation) {
                operationControl.selectedSegment = index
            }
        }
        pageRangeField.stringValue = options.pageRange
        outputNameField.stringValue = options.mergedName
        if let index = PDFImageFormat.allCases.firstIndex(of: options.imageFormat) {
            formatPopup.selectItem(at: index)
        }
        if let index = PDFToolOptions.allowedScales.firstIndex(of: options.imageScale) {
            scalePopup.selectItem(at: index)
        }
        if let index = PDFToolOptions.allowedRotations.firstIndex(of: options.rotationDegrees) {
            rotationPopup.selectItem(at: index)
        }
    }

    private func saveFrame() {
        guard let frame = window?.frame else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameKey)
    }

    /// A saved frame from a now-disconnected monitor would open off-screen.
    private static func clampFrameToVisibleScreen(_ window: NSWindow) {
        let frame = window.frame
        let visibles = NSScreen.screens.map(\.visibleFrame)
        guard !visibles.isEmpty else { return }
        if !visibles.contains(where: { $0.intersects(frame) }) {
            window.center()
            return
        }
        let best = visibles.max { lhs, rhs in
            (lhs.intersection(frame).width * lhs.intersection(frame).height)
                < (rhs.intersection(frame).width * rhs.intersection(frame).height)
        }
        guard let visible = best, visible.intersects(frame), visible != frame else { return }
        var clamped = frame
        clamped.origin.x = min(max(clamped.origin.x, visible.minX),
                               max(visible.minX, visible.maxX - clamped.width))
        clamped.origin.y = min(max(clamped.origin.y, visible.minY),
                               max(visible.minY, visible.maxY - clamped.height))
        window.setFrame(clamped, display: false)
    }
}

// MARK: - Table

@MainActor
extension PDFToolWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("pdfRow")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? PDFToolRowView)
            ?? PDFToolRowView(frame: .zero)
        cell.configure(with: rows[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshRunState()
        updatePageRangeHint()
    }
}

// MARK: - Text field edits

@MainActor
extension PDFToolWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        // Validation is free; the UserDefaults write waits for the edit to end.
        if field === pageRangeField { updatePageRangeHint() }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        saveOptions()
    }

    /// Esc inside a field must still close the window.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            closeAndRelease()
            return true
        }
        return false
    }
}

// MARK: - Row view

/// One list row: icon, file name, "页数 · 大小", and a lock/failure badge.
@MainActor
private final class PDFToolRowView: NSTableCellView {
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("pdfRow")

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown

        nameLabel.font = Theme.bodyMedium()
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        nameLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        detailLabel.font = Theme.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentHuggingPriority(.init(1), for: .horizontal)

        badgeLabel.font = Theme.caption()
        badgeLabel.textColor = .systemOrange
        badgeLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let textColumn = NSStackView(views: [nameLabel, detailLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 1
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        textColumn.setContentHuggingPriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [iconView, textColumn, badgeLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(with row: PDFToolRow) {
        nameLabel.stringValue = row.url.lastPathComponent
        nameLabel.toolTip = row.url.path
        detailLabel.stringValue = row.detailText
        iconView.image = NSWorkspace.shared.icon(forFile: row.url.path)
        if !row.failure.isEmpty {
            badgeLabel.stringValue = row.needsPassword ? "已加密" : "无法读取"
            badgeLabel.textColor = row.needsPassword ? .systemOrange : .systemRed
            badgeLabel.toolTip = row.failure
        } else {
            badgeLabel.stringValue = ""
            badgeLabel.toolTip = nil
        }
    }
}

// MARK: - Drop well

/// Dashed well accepting PDF files and folders; a click opens the picker.
@MainActor
private final class PDFToolDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onPick: (() -> Void)?

    private var isDropTarget = false {
        didSet { if isDropTarget != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        icon.contentTintColor = Theme.accent
        let title = NSTextField(labelWithString: "把 PDF 文件或文件夹拖到这里，或点击选择")
        title.font = Theme.body()
        title.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [icon, title])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("添加 PDF")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Decorative children must not swallow the click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onPick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        (isDropTarget ? Theme.accent.withAlphaComponent(0.12)
            : NSColor.labelColor.withAlphaComponent(0.04)).setFill()
        path.fill()
        (isDropTarget ? Theme.accent : NSColor.labelColor.withAlphaComponent(0.20)).setStroke()
        path.lineWidth = 1.5
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        accept(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        accept(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { isDropTarget = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { isDropTarget = false }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !Self.pdfURLs(from: sender.draggingPasteboard).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.pdfURLs(from: sender.draggingPasteboard)
        isDropTarget = false
        guard !urls.isEmpty else { return false }
        // Let the drag session close before the list rebuilds.
        DispatchQueue.main.async { [weak self] in self?.onDrop?(urls) }
        return true
    }

    private func accept(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.pdfURLs(from: sender.draggingPasteboard)
        isDropTarget = !urls.isEmpty
        return urls.isEmpty ? [] : .copy
    }

    private static func pdfURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        var urls: [URL] = []
        for case let object as NSURL in objects {
            let url = object as URL
            guard url.isFileURL else { continue }
            let standardized = url.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory)
            else { continue }
            guard isDirectory.boolValue || standardized.pathExtension.lowercased() == "pdf" else {
                continue
            }
            urls.append(standardized)
        }
        return urls
    }
}

// MARK: - Formatting

/// Local size formatter: reusing the cleaner's would tie two features together.
private enum PDFToolFormat {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter
    }()

    static func size(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Key handling

/// Esc / ⌘W / ⌘Q close AND release. ⌘V pastes file URLs, but only after the
/// focused control had its own chance (super first), so typing into the
/// page-range field keeps normal text paste.
@MainActor
private final class PDFToolContentView: NSView {
    fileprivate weak var controller: PDFToolWindowController?

    override func layout() {
        super.layout()
        controller?.syncWrappingWidths()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
            // A focused field keeps normal text paste (the field editor is an
            // NSTextView); file-URL paste only applies to the list itself.
            if window?.firstResponder is NSTextView { return false }
            return controller?.pasteFromPasteboard() ?? false
        }
        if event.keyCode == 53 { // Escape
            controller?.closeAndRelease()
            return true
        }
        if flags.contains(.command), event.keyCode == 13 || event.keyCode == 12 { // W or Q
            controller?.closeAndRelease()
            return true
        }
        return false
    }
}
