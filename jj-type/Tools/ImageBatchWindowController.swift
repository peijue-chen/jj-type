//
//  ImageBatchWindowController.swift
//  jj-type
//
//  图片批处理 window: a drag-and-drop list of images/folders on the left, the
//  transform options on the right, and a run/cancel/progress footer.
//
//  Follows the PDFToolWindowController discipline:
//  `.floating` on the Space it was opened on, explicit frame persistence under
//  `jjtype.imageBatch.frame`, and BOTH close paths (closeAndRelease and
//  windowWillClose) clear the list and stop the worker, after which `onClosed`
//  lets the owner drop the controller entirely.
//
//  Main-actor policy: every pixel read/write happens in `ImageBatchEngine` /
//  `ImageBatchDiscovery`, which are `nonisolated` and are only ever called from
//  `Task.detached`. The progress hook is created OUTSIDE the detached task and
//  hops with `Task { @MainActor }` — `MainActor.assumeIsolated` off-main traps on
//  macOS 26 in this project. Thumbnails are produced as `CGImage` off-main and
//  only wrapped in `NSImage` on the main actor.
//
//  Nothing is silent: an empty list, a missing transform, an invalid number or an
//  unreadable file all surface a Chinese inline hint in the status line (plus a
//  beep), and 覆盖原文件 always goes through a sheet naming the file count.
//

import AppKit
import UniformTypeIdentifiers

// MARK: - Row model

/// One entry of the input list. `info` is nil until the background header read
/// comes back, so dropping 300 photos never decodes anything on the main thread.
private struct ImageBatchRow {
    let url: URL
    var info: ImageBatchSourceInfo?
    var thumbnail: NSImage?

    var detailText: String {
        guard let info else { return "读取中…" }
        if !info.readable, let note = info.note { return note }
        return "\(ImageBatchFormat.pixels(info.width, info.height)) · \(ImageBatchFormat.bytes(info.bytes))"
    }

    var badgeText: String {
        guard let info else { return "" }
        return info.readable ? "" : "不可处理"
    }

    var badgeColor: NSColor { .systemRed }
}

// MARK: - Inspection carrier

/// The payload travels in an immutable one-shot box marked `@unchecked Sendable`
/// (a `CGImage` in a plain struct would depend on that type's Sendable status).
nonisolated private final class ImageBatchInspection: @unchecked Sendable {
    let path: String
    let info: ImageBatchSourceInfo
    let thumbnail: CGImage?

    init(url: URL, info: ImageBatchSourceInfo, thumbnail: CGImage?) {
        path = url.standardizedFileURL.path
        self.info = info
        self.thumbnail = thumbnail
    }
}

// MARK: - Window

@MainActor
final class ImageBatchWindowController: NSWindowController, NSWindowDelegate {
    /// Explicit frame persistence (DevTool/PDFTool pattern).
    private static let frameKey = "jjtype.imageBatch.frame"
    /// Remembered custom output directory ("" = default sidecar folder).
    private static let outputDirectoryKey = "jjtype.imageBatch.outputDirectory"
    /// Last-used options, so a watermark caption survives the next launch.
    private static let optionsKey = "jjtype.imageBatch.options"
    private static let recursiveKey = "jjtype.imageBatch.recursive"

    /// Reuse identifier for the list cell.
    fileprivate static let rowID = NSUserInterfaceItemIdentifier("imageBatchRow")

    private static let templateHintText = "模板支持 {序号} {原文件名} {日期} {时间}，例如 image-{序号}-{原文件名}"

    /// Fired when the window closes so the owner nils the whole controller.
    var onClosed: (() -> Void)?

    // Input card.
    private let tableView = NSTableView()
    private let tableScroll = NSScrollView()
    private let dropView = ImageBatchDropView()
    private let addFilesButton = Theme.button("添加图片…", symbol: "photo.badge.plus")
    private let addFolderButton = Theme.button("添加文件夹…", symbol: "folder.badge.plus")
    private let clearButton = Theme.button("清空", symbol: "trash")
    private let recursiveCheck = NSButton(checkboxWithTitle: "包含子文件夹", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "0 张图片")

    // Options card (kept in a scroll view: with the watermark section open the
    // column is taller than the minimum window height).
    private let rightScroll = NSScrollView()
    private let resizePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let resizeField = NSTextField()
    private let resizeUnit = NSTextField(labelWithString: "px")
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let qualitySlider = NSSlider()
    private let qualityLabel = NSTextField(labelWithString: "85%")
    private let watermarkCheck = NSButton(checkboxWithTitle: "添加文字水印", target: nil, action: nil)
    private let watermarkStack = NSStackView()
    private let watermarkField = NSTextField()
    private let watermarkPositionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let watermarkScaleSlider = NSSlider()
    private let watermarkScaleLabel = NSTextField(labelWithString: "5%")
    private let watermarkOpacitySlider = NSSlider()
    private let watermarkOpacityLabel = NSTextField(labelWithString: "75%")
    private let templateField = NSTextField()
    private let templateHint = Theme.hint(ImageBatchWindowController.templateHintText)
    private let metadataPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let optionsExplanation = Theme.hint("")

    // Output card.
    private let outputPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let pathLabel = NSTextField(labelWithString: "")
    private let chooseFolderButton = Theme.button("选择…", symbol: "folder")
    private let outputWarning = Theme.hint("")

    // Footer.
    private let runButton = Theme.primaryButton("开始处理", symbol: "play.fill")
    private let cancelButton = Theme.button("取消", symbol: "xmark")
    private let revealButton = Theme.button("在 Finder 中显示", symbol: "folder")
    private let progressBar = NSProgressIndicator()
    private let stepLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")

    // State.
    private var rows: [ImageBatchRow] = []
    private var runTask: Task<Void, Never>?
    private var runWorker: Task<ImageBatchSummary, Never>?
    private var inspectionWorker: Task<Void, Never>?
    private var cancelFlag: ImageBatchCancelFlag?
    private var isRunning = false
    /// Bumped whenever the list changes so a stale background read cannot paint a
    /// row the user already removed.
    private var inspectionGeneration = 0
    private var lastOutputDirectory: URL?

    // MARK: - Init

    convenience init() {
        let content = ImageBatchContentView(frame: NSRect(x: 0, y: 0, width: 940, height: 620))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 图片批处理"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // Same level as the translation window: the folder the user is working
        // in can cover the tool again; ⌥I's show(files:) activates the app to
        // raise it. The window stays on the Space it was opened on (same rule
        // as ⌥J and the API window).
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.minSize = NSSize(width: 880, height: 580)
        self.init(window: window)
        // A programmatic window has no delegate; the red close button must reach
        // windowWillClose to stop work and let the owner release this controller.
        window.delegate = self
        window.contentViewController = NSViewController()
        window.contentViewController?.view = content
        content.controller = self
        buildLayout(in: content)
        restoreOptions()
        applyOutputMode()
        updatePathLabel()

        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 50, savedRect.height > 50 {
            window.setFrame(savedRect, display: false)
        } else {
            window.center()
        }
        Self.clampFrameToVisibleScreen(window)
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

    /// Opens the window (hotkey / status-menu entry point).
    func present() {
        show(files: [])
    }

    /// Opens the window with files pre-attached (a menu 「用 JJType 批处理」, a Finder
    /// drop, or any entry point that already has URLs).
    func show(files: [URL]) {
        showWindow(nil)
        // Activate FIRST so the key-window promotion sticks over other apps.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if !files.isEmpty { add(urls: files) }
        refreshRunState()
    }

    /// Single explicit close path (Esc / ⌘W): stop the worker, drop the list,
    /// then release.
    func closeAndRelease() {
        releaseHeavyState()
        window?.orderOut(nil)
        onClosed?()
    }

    /// Red close button: NSWindowController is the window's default delegate, so
    /// performClose lands here. The ownership drop is deferred off the close call
    /// stack (deallocating inside windowWillClose recurses into the machinery).
    @objc func windowWillClose(_ notification: Notification) {
        releaseHeavyState()
        DispatchQueue.main.async { [weak self] in self?.onClosed?() }
    }

    private func releaseHeavyState() {
        cancelRunning()
        inspectionWorker?.cancel()
        inspectionWorker = nil
        inspectionGeneration += 1
        rows.removeAll()
        tableView.reloadData()
        stepLabel.stringValue = ""
        lastOutputDirectory = nil
        isRunning = false
        progressBar.isIndeterminate = false
        progressBar.doubleValue = 0
        revealButton.isHidden = true
    }

    // MARK: - Layout

    private func buildLayout(in view: NSView) {
        buildOptionControls()
        buildTable()

        let inputHeader = makeHeader(symbol: "photo.stack", title: "图片列表",
                                     subtitle: "拖入图片或文件夹，也可以按 ⌘V 粘贴 Finder 里复制的文件")
        let inputCard = Theme.card()
        inputCard.content.addArrangedSubview(inputHeader)
        inputCard.content.addArrangedSubview(dropView)
        inputCard.content.addArrangedSubview(tableScroll)
        inputCard.content.addArrangedSubview(makeButtonRow())
        dropView.onDrop = { [weak self] urls in self?.add(urls: urls) }
        dropView.onPick = { [weak self] in self?.chooseFiles() }

        let optionsHeader = makeHeader(symbol: "wand.and.stars", title: "处理方式",
                                       subtitle: "至少选一项才会开始；尺寸 → 水印 → 编码按顺序合成到同一张图")
        let optionsCard = Theme.card()
        optionsCard.content.addArrangedSubview(optionsHeader)
        optionsCard.content.addArrangedSubview(makeControlRow("尺寸", views: [resizePopup, resizeField, resizeUnit]))
        optionsCard.content.addArrangedSubview(makeControlRow("格式", views: [formatPopup, qualitySlider, qualityLabel]))
        optionsCard.content.addArrangedSubview(watermarkCheck)
        optionsCard.content.addArrangedSubview(watermarkStack)
        optionsCard.content.addArrangedSubview(makeControlRow("重命名", views: [templateField]))
        optionsCard.content.addArrangedSubview(templateHint)
        optionsCard.content.addArrangedSubview(makeControlRow("属性", views: [metadataPopup]))
        optionsCard.content.addArrangedSubview(optionsExplanation)

        let outputHeader = makeHeader(symbol: "folder", title: "输出位置",
                                      subtitle: "默认写到每个源文件旁边的「JJType 批处理 <时间>」文件夹")
        let outputCard = Theme.card()
        outputCard.content.addArrangedSubview(outputHeader)
        outputCard.content.addArrangedSubview(makeControlRow("位置", views: [outputPopup, chooseFolderButton]))
        outputCard.content.addArrangedSubview(pathLabel)
        outputCard.content.addArrangedSubview(outputWarning)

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
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let progressColumn = NSStackView(views: [progressBar, stepLabel])
        progressColumn.orientation = .vertical
        progressColumn.alignment = .leading
        progressColumn.spacing = 2
        progressColumn.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footerRow = NSStackView(views: [runButton, cancelButton, revealButton,
                                           progressColumn, spacer, statusLabel])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 10
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        let footerCard = Theme.card()
        footerCard.content.addArrangedSubview(footerRow)
        footerCard.setContentHuggingPriority(.init(1), for: .vertical)
        cancelButton.isHidden = true
        revealButton.isHidden = true

        let leftStack = NSStackView(views: [inputCard])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 14
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        // Extra window height lands on the image list, nothing else.
        leftStack.setContentHuggingPriority(.init(1), for: .vertical)
        inputCard.setContentHuggingPriority(.init(1), for: .vertical)

        let rightStack = NSStackView(views: [optionsCard, outputCard])
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 14
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        // The options column is the one that cannot fit at the minimum window
        // height once the watermark section is open, so it scrolls instead of
        // stretching the cards. A FLIPPED host: a plain document view would start
        // showing the bottom card (same trap the cleaner pages documented).
        let rightHost = ImageBatchFlippedView()
        rightHost.translatesAutoresizingMaskIntoConstraints = false
        rightHost.addSubview(rightStack)
        rightScroll.documentView = rightHost
        rightScroll.hasVerticalScroller = true
        rightScroll.autohidesScrollers = true
        rightScroll.scrollerStyle = .overlay
        rightScroll.drawsBackground = false
        rightScroll.borderType = .noBorder
        rightScroll.automaticallyAdjustsContentInsets = false
        rightScroll.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        rightScroll.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(leftStack)
        view.addSubview(rightScroll)
        view.addSubview(footerCard)

        let inset: CGFloat = 16
        NSLayoutConstraint.activate([
            footerCard.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            footerCard.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            footerCard.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),

            leftStack.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            leftStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            leftStack.bottomAnchor.constraint(equalTo: footerCard.topAnchor, constant: -14),
            leftStack.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.46),
            leftStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),

            rightScroll.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            rightScroll.leadingAnchor.constraint(equalTo: leftStack.trailingAnchor, constant: 14),
            rightScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            rightScroll.bottomAnchor.constraint(equalTo: footerCard.topAnchor, constant: -14),

            rightStack.topAnchor.constraint(equalTo: rightHost.topAnchor, constant: 2),
            rightStack.leadingAnchor.constraint(equalTo: rightHost.leadingAnchor),
            rightStack.trailingAnchor.constraint(equalTo: rightHost.trailingAnchor),
            rightStack.bottomAnchor.constraint(equalTo: rightHost.bottomAnchor, constant: -2),
            rightHost.widthAnchor.constraint(equalTo: rightScroll.contentView.widthAnchor),

            tableScroll.widthAnchor.constraint(equalTo: inputCard.widthAnchor,
                                               constant: -Theme.cardPadding * 2),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            dropView.widthAnchor.constraint(equalTo: inputCard.widthAnchor,
                                            constant: -Theme.cardPadding * 2),
            dropView.heightAnchor.constraint(equalToConstant: 56),
            inputHeader.widthAnchor.constraint(equalTo: inputCard.widthAnchor,
                                               constant: -Theme.cardPadding * 2),

            optionsCard.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            outputCard.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            optionsHeader.widthAnchor.constraint(equalTo: optionsCard.widthAnchor,
                                                 constant: -Theme.cardPadding * 2),
            outputHeader.widthAnchor.constraint(equalTo: outputCard.widthAnchor,
                                                constant: -Theme.cardPadding * 2),
            templateHint.widthAnchor.constraint(equalTo: optionsCard.widthAnchor,
                                                constant: -Theme.cardPadding * 2),
            optionsExplanation.widthAnchor.constraint(equalTo: optionsCard.widthAnchor,
                                                      constant: -Theme.cardPadding * 2),
            watermarkStack.widthAnchor.constraint(equalTo: optionsCard.widthAnchor,
                                                  constant: -Theme.cardPadding * 2),
            pathLabel.widthAnchor.constraint(equalTo: optionsCard.widthAnchor,
                                             constant: -Theme.cardPadding * 2),
            outputWarning.widthAnchor.constraint(equalTo: outputCard.widthAnchor,
                                                 constant: -Theme.cardPadding * 2),
            progressColumn.widthAnchor.constraint(greaterThanOrEqualToConstant: 190),
            statusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
        ])
        // Card rows must not exceed the card, or the stack stretches the card.
        for card in [inputCard, optionsCard, outputCard, footerCard] {
            card.content.widthAnchor.constraint(
                lessThanOrEqualTo: card.widthAnchor, constant: -Theme.cardPadding * 2).isActive = true
        }

        wireFooterActions()
        applyResizeMode()
        applyWatermarkVisibility()
        applyOutputMode()
        updateCountLabel()
    }

    private func wireFooterActions() {
        runButton.target = self
        runButton.action = #selector(runClicked)
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        chooseFolderButton.target = self
        chooseFolderButton.action = #selector(chooseFolderClicked)
        chooseFolderButton.controlSize = .small
        chooseFolderButton.font = .systemFont(ofSize: 12)
        for button in [runButton, cancelButton, revealButton] {
            button.controlSize = .small
            button.font = .systemFont(ofSize: 13)
        }
    }

    private func makeHeader(symbol: String, title: String, subtitle: String) -> NSView {
        let tile = IconTileView(symbol: symbol, side: 26, colors: [Theme.accentDeep, Theme.accent])
        let titleField = Theme.sectionHeader(title)
        let subtitleField = Theme.hint(subtitle)
        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        let row = NSStackView(views: [tile, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return row
    }

    /// Label + controls on one line. The label keeps a fixed width so every row
    /// shares the same left edge (deliberately not NSGridView, whose column
    /// stretching pushed trailing controls out of the card).
    private func makeControlRow(_ label: String, views: [NSView]) -> NSStackView {
        let field = Theme.formLabel(label)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let row = NSStackView(views: [field] + views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func buildTable() {
        let column = NSTableColumn(identifier: Self.rowID)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = 44
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.style = .inset
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.menu = makeRowMenu()
        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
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
        recursiveCheck.font = Theme.caption()
        recursiveCheck.target = self
        recursiveCheck.action = #selector(recursiveChanged)
        recursiveCheck.state = UserDefaults.standard.bool(forKey: Self.recursiveKey) ? .on : .off
        for button in [addFilesButton, addFolderButton, clearButton] {
            button.target = self
            button.controlSize = .small
            button.font = .systemFont(ofSize: 12)
        }
        addFilesButton.action = #selector(addFilesClicked)
        addFolderButton.action = #selector(addFolderClicked)
        clearButton.action = #selector(clearClicked)
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        let row = NSStackView(views: [addFilesButton, addFolderButton, clearButton,
                                      recursiveCheck, spacer, countLabel])
        row.orientation = .horizontal
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeRowMenu() -> NSMenu {
        let menu = NSMenu()
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealSelected), keyEquivalent: "")
        reveal.target = self
        let remove = NSMenuItem(title: "从列表移除", action: #selector(removeSelected), keyEquivalent: "")
        remove.target = self
        menu.addItem(reveal)
        menu.addItem(remove)
        return menu
    }

    // MARK: - Option controls

    private func buildOptionControls() {
        resizePopup.addItems(withTitles: ["不改变尺寸", "按最长边", "按百分比"])
        resizePopup.target = self
        resizePopup.action = #selector(resizeModeChanged)

        resizeField.placeholderString = "2048"
        resizeField.font = Theme.mono()
        resizeField.alignment = .right
        resizeField.delegate = self
        resizeField.translatesAutoresizingMaskIntoConstraints = false
        resizeField.widthAnchor.constraint(equalToConstant: 70).isActive = true
        resizeField.setContentHuggingPriority(.init(1), for: .horizontal)
        resizeUnit.font = Theme.caption()
        resizeUnit.textColor = .secondaryLabelColor
        resizeUnit.translatesAutoresizingMaskIntoConstraints = false
        resizeUnit.widthAnchor.constraint(equalToConstant: 24).isActive = true

        formatPopup.addItems(withTitles: ["保持源格式"] + ImageOutputFormat.allCases.map(\.displayName))
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)

        qualitySlider.minValue = 5
        qualitySlider.maxValue = 100
        qualitySlider.integerValue = 85
        qualitySlider.target = self
        qualitySlider.action = #selector(qualityChanged)
        qualitySlider.translatesAutoresizingMaskIntoConstraints = false
        qualitySlider.widthAnchor.constraint(equalToConstant: 120).isActive = true
        qualityLabel.font = Theme.caption()
        qualityLabel.textColor = .secondaryLabelColor
        qualityLabel.alignment = .right
        qualityLabel.translatesAutoresizingMaskIntoConstraints = false
        qualityLabel.widthAnchor.constraint(equalToConstant: 34).isActive = true

        watermarkCheck.target = self
        watermarkCheck.action = #selector(watermarkToggled)
        watermarkCheck.font = Theme.body()

        watermarkField.placeholderString = "例如 JJType · 2026"
        watermarkField.font = Theme.body()
        watermarkField.delegate = self
        watermarkField.setContentHuggingPriority(.init(1), for: .horizontal)

        watermarkPositionPopup.addItems(withTitles: ImageWatermarkPosition.allCases.map(\.displayName))
        watermarkPositionPopup.target = self
        watermarkPositionPopup.action = #selector(controlChanged)

        watermarkScaleSlider.minValue = 1
        watermarkScaleSlider.maxValue = 40
        watermarkScaleSlider.integerValue = 5
        watermarkScaleSlider.target = self
        watermarkScaleSlider.action = #selector(watermarkScaleChanged)
        watermarkOpacitySlider.minValue = 5
        watermarkOpacitySlider.maxValue = 100
        watermarkOpacitySlider.integerValue = 75
        watermarkOpacitySlider.target = self
        watermarkOpacitySlider.action = #selector(watermarkOpacityChanged)
        for slider in [watermarkScaleSlider, watermarkOpacitySlider] {
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        }
        for label in [watermarkScaleLabel, watermarkOpacityLabel] {
            label.font = Theme.caption()
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 34).isActive = true
        }

        watermarkStack.orientation = .vertical
        watermarkStack.alignment = .leading
        watermarkStack.spacing = Theme.rowSpacing
        watermarkStack.translatesAutoresizingMaskIntoConstraints = false
        watermarkStack.addArrangedSubview(makeControlRow("文字", views: [watermarkField]))
        watermarkStack.addArrangedSubview(makeControlRow("位置", views: [watermarkPositionPopup]))
        watermarkStack.addArrangedSubview(makeControlRow("字号", views: [watermarkScaleSlider, watermarkScaleLabel]))
        watermarkStack.addArrangedSubview(makeControlRow("透明", views: [watermarkOpacitySlider,
                                                                        watermarkOpacityLabel]))

        templateField.placeholderString = "留空 = 原名"
        templateField.font = Theme.mono()
        templateField.delegate = self
        templateField.setContentHuggingPriority(.init(1), for: .horizontal)
        templateHint.lineBreakMode = .byWordWrapping
        templateHint.maximumNumberOfLines = 2

        metadataPopup.addItems(withTitles: ImageMetadataPolicy.allCases.map(\.displayName))
        metadataPopup.target = self
        metadataPopup.action = #selector(controlChanged)
        optionsExplanation.stringValue =
            "EXIF 方向会自动写进像素（手机照片不会躺倒）；「属性」默认不保留，因此 GPS 一定被去掉。"
            + "质量只影响 JPEG / HEIC / TIFF，PNG 是无损的。"
        optionsExplanation.lineBreakMode = .byWordWrapping
        optionsExplanation.maximumNumberOfLines = 3

        outputPopup.addItems(withTitles: [
            "源文件旁的默认文件夹",
            "指定文件夹…",
            "覆盖原文件（需确认）",
        ])
        outputPopup.target = self
        outputPopup.action = #selector(outputChanged)
    }

    private func applyResizeMode() {
        switch max(0, resizePopup.indexOfSelectedItem) {
        case 1:
            resizeField.isEnabled = !isRunning
            if resizeUnit.stringValue == "%" { resizeField.stringValue = "" }
            resizeUnit.stringValue = "px"
            resizeField.placeholderString = "2048"
            resizePopup.toolTip = "只缩小不放大：最长边超过该值时等比缩小"
        case 2:
            resizeField.isEnabled = !isRunning
            if resizeUnit.stringValue == "px" { resizeField.stringValue = "" }
            resizeUnit.stringValue = "%"
            resizeField.placeholderString = "80"
            resizePopup.toolTip = "相对显示尺寸的百分比，可大于 100（放大只会发糊）"
        default:
            resizeField.isEnabled = false
            resizeUnit.stringValue = ""
            resizePopup.toolTip = "保持原始尺寸"
        }
        validateResizeField()
    }

    private func applyWatermarkVisibility() {
        watermarkStack.isHidden = watermarkCheck.state != .on
    }

    private func applyOutputMode() {
        switch max(0, outputPopup.indexOfSelectedItem) {
        case 1:
            chooseFolderButton.isHidden = false
            outputWarning.stringValue = "所有结果写入同一个目录，重名会自动追加「 2」。"
            outputWarning.textColor = .secondaryLabelColor
        case 2:
            chooseFolderButton.isHidden = true
            outputWarning.stringValue = "覆盖原文件：开始前会再确认一次；新内容先写临时文件，编码失败不会损坏原图，"
                + "但被替换的旧文件不可恢复。"
            outputWarning.textColor = .systemRed
            outputWarning.maximumNumberOfLines = 3
        default:
            chooseFolderButton.isHidden = true
            outputWarning.stringValue = "每个源文件旁各建一个「JJType 批处理 <时间>」文件夹，原图不动。"
            outputWarning.textColor = .secondaryLabelColor
        }
    }

    // MARK: - File list

    private func add(urls: [URL]) {
        guard !urls.isEmpty else {
            showStatus("没有可添加的内容，请拖入图片或文件夹。", color: .systemRed)
            return
        }
        // Folder expansion walks the disk, so it goes off the main actor.
        let recursive = recursiveCheck.state == .on
        inspectionGeneration += 1
        let generation = inspectionGeneration
        weak var controller = self
        inspectionWorker?.cancel()
        let worker = Task.detached(priority: .userInitiated) {
            ImageBatchDiscovery.expand(urls: urls, recursive: recursive)
        }
        inspectionWorker = Task { @MainActor in
            let found = await worker.value
            controller?.insert(found.files, ignored: found.ignored, generation: generation)
        }
    }

    private func insert(_ files: [URL], ignored: Int, generation: Int) {
        // A cancelled or superseded walk must never repopulate a list the user has
        // since cleared (or closed with).
        guard generation == inspectionGeneration else { return }
        let existing = Set(rows.map { $0.url.standardizedFileURL.path })
        var added = 0
        for url in files where !existing.contains(url.standardizedFileURL.path) {
            rows.append(ImageBatchRow(url: url))
            added += 1
        }
        tableView.reloadData()
        if added > 0 {
            var text = "已添加 \(added) 张图片"
            if ignored > 0 { text += "，忽略 \(ignored) 项（非图片 / 无法读取 / 空文件夹）" }
            showStatus(text, color: .secondaryLabelColor)
            scheduleInspection()
        } else if files.isEmpty {
            showFailure("没有找到图片文件（忽略 \(ignored) 项）。支持 jpg / png / heic / tiff / gif / webp 与常见 RAW。")
        } else {
            showStatus("这些图片已经在列表里了。", color: .secondaryLabelColor)
        }
        updateCountLabel()
        refreshRunState()
    }

    /// Header read + downsampled thumbnail for every row, off the main actor.
    private func scheduleInspection() {
        let targets = rows.map(\.url)
        guard !targets.isEmpty else { return }
        inspectionGeneration += 1
        let generation = inspectionGeneration
        weak var controller = self
        inspectionWorker?.cancel()
        inspectionWorker = Task.detached(priority: .utility) {
            for url in targets {
                if Task.isCancelled { return }
                let info = ImageBatchDiscovery.inspect(url)
                let thumb = info.readable ? ImageBatchDiscovery.thumbnail(at: url, maxPixel: 96) : nil
                if Task.isCancelled { return }
                let payload = ImageBatchInspection(url: url, info: info, thumbnail: thumb)
                Task { @MainActor in controller?.apply(payload, generation: generation) }
            }
        }
    }

    private func apply(_ payload: ImageBatchInspection, generation: Int) {
        guard generation == inspectionGeneration,
              let index = rows.firstIndex(where: { $0.url.standardizedFileURL.path == payload.path })
        else { return }
        rows[index].info = payload.info
        if let cgImage = payload.thumbnail {
            // NSImage is only ever built here, on the main actor.
            let height = 32 * CGFloat(cgImage.height) / CGFloat(max(1, cgImage.width))
            rows[index].thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: 32, height: height))
        }
        tableView.reloadData(forRowIndexes: IndexSet(integer: index),
                             columnIndexes: IndexSet(integer: 0))
        updateCountLabel()
    }

    private func updateCountLabel() {
        let unreadable = rows.filter { $0.info?.readable == false }.count
        let bytes = rows.reduce(Int64(0)) { $0 + ($1.info?.bytes ?? 0) }
        var text = rows.isEmpty ? "0 张图片" : "\(rows.count) 张图片 · \(ImageBatchFormat.bytes(bytes))"
        if unreadable > 0 { text += " · \(unreadable) 张无法处理" }
        countLabel.stringValue = text
    }

    @objc private func addFilesClicked() { chooseFiles() }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择图片"
        panel.message = "可选择多个图片文件"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }

    @objc private func addFolderClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择文件夹"
        panel.message = "文件夹里的图片会加入列表（是否递归子文件夹见左下角开关）"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }

    @objc private func clearClicked() {
        guard !rows.isEmpty else {
            showStatus("列表已经是空的。", color: .secondaryLabelColor)
            return
        }
        rows.removeAll()
        inspectionGeneration += 1
        inspectionWorker?.cancel()
        inspectionWorker = nil
        tableView.reloadData()
        updateCountLabel()
        showStatus("已清空列表。", color: .secondaryLabelColor)
        refreshRunState()
    }

    @objc private func removeSelected() {
        guard let index = selectedRowIndex() else {
            showStatus("请先在列表里选中一张图片。", color: .systemRed)
            return
        }
        let removed = rows.remove(at: index)
        tableView.reloadData()
        updateCountLabel()
        showStatus("已移除「\(removed.url.lastPathComponent)」", color: .secondaryLabelColor)
        refreshRunState()
    }

    @objc private func rowDoubleClicked() {
        guard let index = selectedRowIndex() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([rows[index].url])
    }

    @objc private func revealSelected() {
        guard let index = selectedRowIndex() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([rows[index].url])
    }

    @objc private func recursiveChanged() {
        UserDefaults.standard.set(recursiveCheck.state == .on, forKey: Self.recursiveKey)
    }

    private func selectedRowIndex() -> Int? {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count else { return nil }
        return row
    }

    // MARK: - Option change handlers

    @objc private func resizeModeChanged() {
        applyResizeMode()
        saveOptions()
    }

    @objc private func formatChanged() {
        saveOptions()
    }

    @objc private func watermarkToggled() {
        applyWatermarkVisibility()
        saveOptions()
    }

    @objc private func qualityChanged() {
        qualityLabel.stringValue = "\(qualitySlider.integerValue)%"
        saveOptions()
    }

    @objc private func watermarkScaleChanged() {
        watermarkScaleLabel.stringValue = "\(watermarkScaleSlider.integerValue)%"
        saveOptions()
    }

    @objc private func watermarkOpacityChanged() {
        watermarkOpacityLabel.stringValue = "\(watermarkOpacitySlider.integerValue)%"
        saveOptions()
    }

    @objc private func controlChanged() {
        saveOptions()
    }

    // MARK: - Request building

    /// Builds the engine request, or returns the Chinese reason it cannot run.
    private func buildRequest(allowOverwrite: Bool) -> (request: ImageBatchRequest?, problem: String?) {
        var request = ImageBatchRequest()
        request.sources = rows.map(\.url)
        request.allowOverwrite = allowOverwrite
        request.stampDate = Date()

        switch max(0, resizePopup.indexOfSelectedItem) {
        case 1:
            guard let pixels = Int(resizeField.stringValue.trimmingCharacters(in: .whitespaces)),
                  pixels >= 16, pixels <= 30_000 else {
                return (nil, "最长边需要填 16–30000 之间的整数像素值。")
            }
            request.resize = .longestEdge(pixels)
        case 2:
            guard let percent = Int(resizeField.stringValue.trimmingCharacters(in: .whitespaces)),
                  percent >= 5, percent <= 400 else {
                return (nil, "缩放百分比需要填 5–400 之间的整数（只缩小就填小于 100 的数）。")
            }
            request.resize = .percentage(percent)
        default:
            request.resize = .keep
        }

        let formatIndex = max(0, formatPopup.indexOfSelectedItem)
        request.format = formatIndex == 0 ? nil : ImageOutputFormat.allCases[formatIndex - 1]
        request.quality = Double(min(100, max(5, qualitySlider.integerValue))) / 100

        if watermarkCheck.state == .on {
            var watermark = ImageWatermark.standard
            watermark.text = watermarkField.stringValue
            let positionIndex = max(0, watermarkPositionPopup.indexOfSelectedItem)
            watermark.position = ImageWatermarkPosition.allCases[
                min(positionIndex, ImageWatermarkPosition.allCases.count - 1)]
            watermark.fontScale = Double(min(40, max(1, watermarkScaleSlider.integerValue))) / 100
            watermark.opacity = Double(min(100, max(5, watermarkOpacitySlider.integerValue))) / 100
            guard watermark.isEnabled else {
                return (nil, "已勾选「添加文字水印」但没有填文字：请填写水印内容，或取消勾选。")
            }
            request.watermark = watermark
        } else {
            request.watermark = nil
        }

        let template = templateField.stringValue.trimmingCharacters(in: .whitespaces)
        request.renameTemplate = template.isEmpty ? nil : template

        let metadataIndex = max(0, metadataPopup.indexOfSelectedItem)
        request.metadata = ImageMetadataPolicy.allCases[
            min(metadataIndex, ImageMetadataPolicy.allCases.count - 1)]

        switch max(0, outputPopup.indexOfSelectedItem) {
        case 1:
            guard let directory = customOutputDirectory else {
                return (nil, "还没有选择输出目录：请点「选择…」，或把位置改回默认。")
            }
            request.output = .directory(directory)
        case 2:
            request.output = .overwriteSource
        default:
            request.output = .sidecar
        }

        guard request.hasAnyTransform else {
            return (nil, "还没有选择任何处理方式：请设置尺寸、格式、水印或重命名中的至少一项。")
        }
        if request.output.isOverwrite, !allowOverwrite {
            return (nil, "覆盖原文件需要先确认。")
        }
        if let blocker = ImageBatchEngine.validate(request) {
            return (nil, blocker)
        }
        return (request, nil)
    }

    @objc private func runClicked() {
        guard !isRunning else { return }
        guard !rows.isEmpty else {
            showFailure("列表是空的：请先拖入图片、按 ⌘V 粘贴，或点「添加图片…」。")
            return
        }
        let readable = rows.filter { $0.info?.readable != false }.count
        if readable == 0 {
            showFailure("列表里的 \(rows.count) 个文件都无法读取，请确认它们是有效图片。")
            return
        }
        let built = buildRequest(allowOverwrite: false)
        if let problem = built.problem {
            showFailure(problem)
            return
        }
        guard let request = built.request else { return }
        if request.output.isOverwrite {
            confirmOverwrite(request: request)
        } else {
            start(request: request, skipped: rows.count - readable)
        }
    }

    /// Destructive-mode gate: the sheet names the exact file count, and 取消 is the
    /// default button so a stray Return never rewrites anyone's photos.
    private func confirmOverwrite(request: ImageBatchRequest) {
        guard let window else {
            start(request: request, skipped: 0)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "覆盖原文件？"
        alert.informativeText = """
        将原地替换 \(request.sources.count) 张图片。
        • 新内容先写入临时文件，成功后才替换，编码失败不会损坏原图。
        • 改变输出格式时扩展名会变（旧文件被删除），文件名模板在覆盖模式下不生效。
        • 被替换的旧文件不可恢复，建议先备份或改用默认文件夹。
        """
        alert.addButton(withTitle: "确认覆盖")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\r"
        alert.beginSheetModal(for: window) { [weak self] response in
            let approved = response == .alertFirstButtonReturn
            Task { @MainActor in
                guard let self, !self.isRunning else { return }
                guard approved else {
                    self.showStatus("已取消覆盖，未修改任何文件。", color: .secondaryLabelColor)
                    return
                }
                var confirmed = request
                confirmed.allowOverwrite = true
                self.start(request: confirmed, skipped: 0)
            }
        }
    }

    private func start(request: ImageBatchRequest, skipped: Int) {
        saveOptions()
        cancelRunning()
        let flag = ImageBatchCancelFlag()
        cancelFlag = flag
        isRunning = true
        lastOutputDirectory = nil
        setRunningUI(true)
        var status = "正在处理 \(request.sources.count) 张图片…"
        if skipped > 0 { status += "（\(skipped) 张已标记为无法读取，仍会尝试）" }
        showStatus(status, color: .secondaryLabelColor)
        stepLabel.stringValue = ""
        CaptureToast.shared.show("开始批处理", symbol: "photo.stack", duration: 1.4)

        // The detached worker is created HERE (not inside the MainActor task) and
        // the hook hops explicitly — MainActor.assumeIsolated inside it would trap.
        weak var controller = self
        let progress: @Sendable (ImageBatchProgress) -> Void = { update in
            Task { @MainActor in controller?.applyProgress(update) }
        }
        let worker = Task.detached(priority: .userInitiated) {
            ImageBatchEngine.process(request, cancel: flag, progress: progress)
        }
        runWorker = worker
        runTask = Task { [weak self] in
            let summary = await worker.value
            guard let self, self.isRunning, !worker.isCancelled else { return }
            self.presentResult(summary)
        }
    }

    private func applyProgress(_ update: ImageBatchProgress) {
        guard isRunning else { return }
        let total = max(1, update.total)
        progressBar.doubleValue = min(1, max(0, Double(update.completed) / Double(total)))
        // `currentName` is the item that JUST finished (the emitter bumps after it
        // stores its result), so the label reads as progress, never as a guess.
        let headline = update.currentName.isEmpty
            ? "已处理 \(update.completed)/\(update.total)"
            : "已处理 \(update.completed)/\(update.total)（最近 \(update.currentName)）"
        stepLabel.stringValue = "\(headline) · \(ImageBatchFormat.bytes(update.doneBytes))"
    }

    private func presentResult(_ summary: ImageBatchSummary) {
        isRunning = false
        setRunningUI(false)
        stepLabel.stringValue = ""
        progressBar.doubleValue = summary.cancelled ? 0 : 1
        lastOutputDirectory = summary.firstOutputDirectory
        revealButton.isHidden = lastOutputDirectory == nil

        statusLabel.stringValue = summary.resultText
        if summary.cancelled {
            statusLabel.textColor = .secondaryLabelColor
        } else if summary.failed == 0 {
            statusLabel.textColor = .systemGreen
        } else {
            statusLabel.textColor = .systemOrange
        }
        statusLabel.toolTip = detailText(for: summary)

        CaptureToast.shared.show(summary.resultText,
                                 symbol: summary.failed == 0 && !summary.cancelled
                                     ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                 duration: 2.6)
        if summary.failed > 0 { NSSound.beep() }
        // Overwrite mode replaced files in place, so the sizes in the list are
        // stale — re-read them off the main actor.
        scheduleInspection()
    }

    /// Failure + warning lines behind the status label (the tooltip keeps the
    /// footer short while every per-file reason stays reachable).
    private func detailText(for summary: ImageBatchSummary) -> String {
        var lines: [String] = []
        for result in summary.failedResults.prefix(30) {
            lines.append(result.lineText)
        }
        if summary.failedResults.count > 30 {
            lines.append("… 另有 \(summary.failedResults.count - 30) 项失败")
        }
        for warning in summary.warningLines.prefix(30) {
            lines.append("提示：\(warning)")
        }
        if lines.isEmpty {
            return summary.results.map(\.lineText).joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }

    @objc private func revealClicked() {
        guard let directory = lastOutputDirectory else {
            showStatus("还没有可显示的输出目录。", color: .systemRed)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    @objc private func cancelClicked() {
        cancelFlag?.set()
        cancelRunning()
        isRunning = false
        setRunningUI(false)
        showStatus("已取消（已写出的文件会保留）。", color: .secondaryLabelColor)
        stepLabel.stringValue = ""
        progressBar.doubleValue = 0
    }

    private func cancelRunning() {
        // Engine workers run inside concurrentPerform and check this explicit flag;
        // Task.isCancelled does not reach them. Set it before dropping our references,
        // especially when the window closes while a batch is still writing files.
        cancelFlag?.set()
        runTask?.cancel()
        runTask = nil
        runWorker?.cancel()
        runWorker = nil
        cancelFlag = nil
    }

    private func setRunningUI(_ running: Bool) {
        runButton.isEnabled = !running
        cancelButton.isHidden = !running
        addFilesButton.isEnabled = !running
        addFolderButton.isEnabled = !running
        clearButton.isEnabled = !running
        for control: NSPopUpButton in [resizePopup, formatPopup, metadataPopup, outputPopup] {
            control.isEnabled = !running
        }
        for control: NSControl in [templateField, watermarkField, qualitySlider,
                                   watermarkScaleSlider, watermarkOpacitySlider] {
            control.isEnabled = !running
        }
        watermarkCheck.isEnabled = !running
        applyResizeMode()
        if running {
            progressBar.isIndeterminate = false
            progressBar.doubleValue = 0
        }
        refreshRunState()
    }

    private func refreshRunState() {
        revealButton.isHidden = lastOutputDirectory == nil
        updateCountLabel()
        if isRunning {
            runButton.isEnabled = false
            return
        }
        runButton.isEnabled = !rows.isEmpty
        runButton.toolTip = rows.isEmpty ? "先添加要处理的图片" : nil
    }

    private func showStatus(_ text: String, color: NSColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
    }

    /// Failures are never silent: inline red text plus a beep. An alert would steal
    /// focus from the window the user is still configuring.
    private func showFailure(_ text: String) {
        showStatus(text, color: .systemRed)
        NSSound.beep()
    }

    // MARK: - Paste

    /// ⌘V with the window key: paste image file URLs copied in Finder.
    func pasteFromPasteboard() -> Bool {
        let pasteboard = NSPasteboard.general
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        var urls: [URL] = []
        for case let nsURL as NSURL in objects {
            let url = (nsURL as URL).standardizedFileURL
            guard url.isFileURL else { continue }
            urls.append(url)
        }
        guard !urls.isEmpty else {
            showStatus("剪贴板里没有文件（先在 Finder 里复制图片或文件夹，再按 ⌘V）。", color: .systemRed)
            return false
        }
        add(urls: urls)
        return true
    }

    // MARK: - Output directory

    private var customOutputDirectory: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: Self.outputDirectoryKey),
                  !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            UserDefaults.standard.set(newValue?.path ?? "", forKey: Self.outputDirectoryKey)
        }
    }

    private func updatePathLabel() {
        if outputPopup.indexOfSelectedItem == 1, let directory = customOutputDirectory {
            pathLabel.stringValue = directory.path
            pathLabel.textColor = .labelColor
        } else {
            pathLabel.stringValue = "默认 · 源文件旁的「\(ImageBatchEngine.sidecarFolderName(date: Date()))」"
            pathLabel.textColor = .secondaryLabelColor
        }
        pathLabel.font = Theme.mono()
        pathLabel.lineBreakMode = .byTruncatingMiddle
    }

    @objc private func chooseFolderClicked() {
        let panel = NSOpenPanel()
        panel.title = "选择输出目录"
        panel.prompt = "使用这个目录"
        panel.message = "所有处理结果都会写入这个目录（重名会自动追加「 2」）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        customOutputDirectory = url
        updatePathLabel()
        showStatus("输出目录已记住，下次打开仍然使用它。", color: .secondaryLabelColor)
    }

    // MARK: - Persistence

    /// Plain dictionary (never a Codable blob): a missing key falls back to the
    /// default instead of wiping every stored option.
    private func saveOptions() {
        let payload: [String: Any] = [
            "resizeMode": max(0, resizePopup.indexOfSelectedItem),
            "resizeValue": resizeField.stringValue,
            "formatIndex": max(0, formatPopup.indexOfSelectedItem),
            "quality": qualitySlider.integerValue,
            "watermarkOn": watermarkCheck.state == .on,
            "watermarkText": watermarkField.stringValue,
            "watermarkPosition": max(0, watermarkPositionPopup.indexOfSelectedItem),
            "watermarkScale": watermarkScaleSlider.integerValue,
            "watermarkOpacity": watermarkOpacitySlider.integerValue,
            "template": templateField.stringValue,
            "metadataIndex": max(0, metadataPopup.indexOfSelectedItem),
            "outputMode": max(0, outputPopup.indexOfSelectedItem),
        ]
        UserDefaults.standard.set(payload, forKey: Self.optionsKey)
    }

    private func restoreOptions() {
        guard let payload = UserDefaults.standard.dictionary(forKey: Self.optionsKey) else {
            resizeField.stringValue = "2048"
            return
        }
        if let mode = payload["resizeMode"] as? Int, mode >= 0, mode < resizePopup.numberOfItems {
            resizePopup.selectItem(at: mode)
        }
        if let value = payload["resizeValue"] as? String { resizeField.stringValue = value }
        if let index = payload["formatIndex"] as? Int, index >= 0, index < formatPopup.numberOfItems {
            formatPopup.selectItem(at: index)
        }
        if let quality = payload["quality"] as? Int {
            qualitySlider.integerValue = min(100, max(5, quality))
            qualityLabel.stringValue = "\(qualitySlider.integerValue)%"
        }
        watermarkCheck.state = (payload["watermarkOn"] as? Bool) == true ? .on : .off
        if let text = payload["watermarkText"] as? String { watermarkField.stringValue = text }
        if let index = payload["watermarkPosition"] as? Int,
           index >= 0, index < watermarkPositionPopup.numberOfItems {
            watermarkPositionPopup.selectItem(at: index)
        }
        if let scale = payload["watermarkScale"] as? Int {
            watermarkScaleSlider.integerValue = min(40, max(1, scale))
            watermarkScaleLabel.stringValue = "\(watermarkScaleSlider.integerValue)%"
        }
        if let opacity = payload["watermarkOpacity"] as? Int {
            watermarkOpacitySlider.integerValue = min(100, max(5, opacity))
            watermarkOpacityLabel.stringValue = "\(watermarkOpacitySlider.integerValue)%"
        }
        if let template = payload["template"] as? String { templateField.stringValue = template }
        if let index = payload["metadataIndex"] as? Int,
           index >= 0, index < metadataPopup.numberOfItems {
            metadataPopup.selectItem(at: index)
        }
        if let mode = payload["outputMode"] as? Int, mode >= 0, mode < outputPopup.numberOfItems {
            outputPopup.selectItem(at: mode)
        }
        applyResizeMode()
        applyWatermarkVisibility()
        updateTemplateHint()
    }

    @objc private func outputChanged() {
        if outputPopup.indexOfSelectedItem == 1, customOutputDirectory == nil {
            chooseFolderClicked()
            if customOutputDirectory == nil {
                outputPopup.selectItem(at: 0)
                showStatus("未选择输出目录，已改回默认的批处理文件夹。", color: .secondaryLabelColor)
            }
        }
        applyOutputMode()
        updatePathLabel()
        saveOptions()
    }

    private func saveFrame() {
        guard let frame = window?.frame else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameKey)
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

// MARK: - Table

@MainActor
extension ImageBatchWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.rowID, owner: self) as? ImageBatchRowView)
            ?? ImageBatchRowView(frame: .zero)
        cell.configure(with: rows[row], index: row, target: self, action: #selector(rowDeleteClicked(_:)))
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshRunState()
    }

    /// Per-row remove. The cell's button tag is re-set on every configure, so it
    /// always addresses the row it currently draws.
    @objc fileprivate func rowDeleteClicked(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0, index < rows.count else { return }
        let removed = rows.remove(at: index)
        tableView.reloadData()
        updateCountLabel()
        showStatus("已移除「\(removed.url.lastPathComponent)」", color: .secondaryLabelColor)
        refreshRunState()
    }
}

// MARK: - Text field delegation

@MainActor
extension ImageBatchWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === resizeField { validateResizeField() }
        if field === templateField { updateTemplateHint() }
        saveOptions()
    }
}

// MARK: - Inline validation

extension ImageBatchWindowController {
    /// Feedback while the number is still being typed — a bad value must not wait
    /// until 开始处理 to be refused.
    fileprivate func validateResizeField() {
        let text = resizeField.stringValue.trimmingCharacters(in: .whitespaces)
        guard resizePopup.indexOfSelectedItem != 0, !text.isEmpty else {
            resizeField.textColor = .controlTextColor
            return
        }
        guard let value = Int(text) else {
            resizeField.textColor = .systemRed
            return
        }
        let ok = resizePopup.indexOfSelectedItem == 1
            ? (value >= 16 && value <= 30_000)
            : (value >= 5 && value <= 400)
        resizeField.textColor = ok ? .controlTextColor : .systemRed
    }

    fileprivate func updateTemplateHint() {
        let text = templateField.stringValue
        let known = ["序号", "index", "原文件名", "name", "日期", "date", "时间", "time"]
        guard !text.isEmpty else {
            templateHint.stringValue = Self.templateHintText
            templateHint.textColor = .secondaryLabelColor
            return
        }
        var unknown: [String] = []
        var remainder = Substring(text)
        while let open = remainder.firstIndex(of: "{") {
            guard let close = remainder[open...].firstIndex(of: "}"), close != open else {
                unknown.append("未闭合的 {")
                break
            }
            let token = String(remainder[remainder.index(after: open)..<close])
            if !known.contains(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) {
                unknown.append("{\(token)}")
            }
            remainder = remainder[remainder.index(after: close)...]
        }
        if unknown.isEmpty {
            templateHint.stringValue = "第一个文件将命名为：\(templatePreview())"
            templateHint.textColor = .secondaryLabelColor
        } else {
            templateHint.stringValue = "无法识别的占位符：\(unknown.joined(separator: "、"))（会原样写进文件名）"
            templateHint.textColor = .systemOrange
        }
    }

    /// What the first file would actually be called — the fastest way to spot a
    /// broken template.
    private func templatePreview() -> String {
        let stem = rows.first?.url.deletingPathExtension().lastPathComponent ?? "photo"
        let tokens = Self.templateDateTokens(Date())
        var preview = templateField.stringValue
        preview = preview.replacingOccurrences(of: "{序号}", with: "01")
        preview = preview.replacingOccurrences(of: "{index}", with: "01", options: .caseInsensitive)
        preview = preview.replacingOccurrences(of: "{原文件名}", with: stem)
        preview = preview.replacingOccurrences(of: "{name}", with: stem, options: .caseInsensitive)
        preview = preview.replacingOccurrences(of: "{日期}", with: tokens.date)
        preview = preview.replacingOccurrences(of: "{date}", with: tokens.date, options: .caseInsensitive)
        preview = preview.replacingOccurrences(of: "{时间}", with: tokens.time)
        preview = preview.replacingOccurrences(of: "{time}", with: tokens.time, options: .caseInsensitive)
        return preview.isEmpty ? "（沿用原名）" : preview
    }

    private static func templateDateTokens(_ date: Date) -> (date: String, time: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        let dateString = formatter.string(from: date)
        formatter.dateFormat = "HHmmss"
        return (dateString, formatter.string(from: date))
    }
}

// MARK: - Row view

/// One list row: thumbnail + name + "尺寸 · 大小" + failure badge + remove button.
@MainActor
final class ImageBatchRowView: NSTableCellView {
    private let thumbWell = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let deleteButton = Theme.iconButton(symbol: "xmark.circle", toolTip: "从列表移除")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = ImageBatchWindowController.rowID

        thumbWell.translatesAutoresizingMaskIntoConstraints = false
        thumbWell.imageScaling = .scaleProportionallyUpOrDown
        thumbWell.wantsLayer = true
        thumbWell.layer?.cornerRadius = 4
        thumbWell.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            thumbWell.widthAnchor.constraint(equalToConstant: 32),
            thumbWell.heightAnchor.constraint(equalToConstant: 32),
        ])

        nameLabel.font = Theme.bodyMedium()
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1

        detailLabel.font = Theme.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1

        badgeLabel.font = Theme.caption()
        badgeLabel.textColor = .systemRed
        badgeLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        deleteButton.contentTintColor = .tertiaryLabelColor

        let textColumn = NSStackView(views: [nameLabel, detailLabel])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 1

        let row = NSStackView(views: [thumbWell, textColumn, badgeLabel, deleteButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            textColumn.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // `fileprivate`: the row model it consumes is a file-private struct, so an
    // internal method signature would leak it.
    fileprivate func configure(with row: ImageBatchRow,
                   index: Int,
                   target: AnyObject?,
                   action: Selector?) {
        nameLabel.stringValue = row.url.lastPathComponent
        nameLabel.toolTip = row.url.path
        detailLabel.stringValue = row.detailText
        badgeLabel.stringValue = row.badgeText
        badgeLabel.textColor = row.badgeColor
        if let thumbnail = row.thumbnail {
            thumbWell.image = thumbnail
        } else if row.info == nil {
            // Still being read in the background.
            thumbWell.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        } else {
            // Read finished with no bitmap (unreadable, or a codec we cannot render):
            // the Finder icon explains the red badge without waiting for a thumbnail.
            thumbWell.image = NSWorkspace.shared.icon(forFile: row.url.path)
        }
        deleteButton.tag = index
        deleteButton.target = target
        deleteButton.action = action
    }
}

// MARK: - Drop well

/// Dashed well accepting image files AND folders; a click opens the picker.
@MainActor
final class ImageBatchDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onPick: (() -> Void)?

    private var isDropTarget = false {
        didSet { guard isDropTarget != oldValue else { return }; needsDisplay = true }
    }
    private var isHovered = false {
        didSet { guard isHovered != oldValue else { return }; needsDisplay = true }
    }
    private var hoverTracking: NSTrackingArea?
    private var mouseDownInside = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        icon.contentTintColor = Theme.accent
        icon.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "把图片或文件夹拖到这里，或点击选择")
        title.font = Theme.body()
        title.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [icon, title])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("添加图片或文件夹")
        setAccessibilityHelp("把图片文件或文件夹拖到这里，或点击选择")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); isHovered = true }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Decorative children must not swallow the click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) { mouseDownInside = true }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownInside else { return }
        mouseDownInside = false
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onPick?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPick else { return false }
        onPick()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        let fill: NSColor
        if isDropTarget {
            fill = Theme.accent.withAlphaComponent(0.12)
        } else if isHovered {
            fill = Theme.accent.withAlphaComponent(0.05)
        } else {
            fill = NSColor.labelColor.withAlphaComponent(0.04)
        }
        fill.setFill()
        path.fill()
        let stroke: NSColor
        if isDropTarget {
            stroke = Theme.accent
        } else if isHovered {
            stroke = Theme.accent.withAlphaComponent(0.55)
        } else {
            stroke = NSColor.labelColor.withAlphaComponent(0.20)
        }
        stroke.setStroke()
        path.lineWidth = 1.5
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }

    // MARK: - NSDraggingDestination

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.acceptedURLs(from: sender.draggingPasteboard)
        isDropTarget = !urls.isEmpty
        return urls.isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.acceptedURLs(from: sender.draggingPasteboard)
        isDropTarget = !urls.isEmpty
        return urls.isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { isDropTarget = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { isDropTarget = false }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !Self.acceptedURLs(from: sender.draggingPasteboard).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.acceptedURLs(from: sender.draggingPasteboard)
        isDropTarget = false
        guard !urls.isEmpty else { return false }
        // Let the drag session close before the list rebuilds.
        DispatchQueue.main.async { [weak self] in self?.onDrop?(urls) }
        return true
    }

    /// Folders always pass (their contents decide); a plain file needs an extension
    /// the engine can decode, so a dropped archive never enters the list.
    private static func acceptedURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        let fm = FileManager.default
        var seen = Set<String>()
        var urls: [URL] = []
        for case let nsURL as NSURL in objects {
            let url = (nsURL as URL).standardizedFileURL
            guard url.isFileURL, seen.insert(url.path).inserted else { continue }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue || ImageBatchDiscovery.isImageFile(url) else { continue }
            urls.append(url)
        }
        return urls
    }
}

// MARK: - Flipped document host

/// Non-flipped document views pin their content to the BOTTOM of the clip view,
/// which would open this column showing the 输出 card. Flipping it makes the
/// constraint-pinned top the visible top.
private final class ImageBatchFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Key handling

/// Esc / ⌘W close AND release. ⌘V pastes image file URLs, but only after the
/// focused control had its own chance (super first), so typing into the rename
/// template field keeps normal text paste.
private final class ImageBatchContentView: NSView {
    fileprivate weak var controller: ImageBatchWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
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
        return super.performKeyEquivalent(with: event)
    }
}
