//
//  CleanerPages.swift
//  jj-type
//
//  Base page infrastructure: a header strip + a scrollable body card area +
//  a detail slot + a footer (selection summary, progress, primary action).
//  Pages fill the slots and call `runScan` / `runDelete`, which own the task
//  lifecycle so cancelling is uniform everywhere.
//
//  The body scrolls because the window is resizable and the detail panel eats
//  vertical space: a stack pinned to a fixed height used to clip the last card.
//

import AppKit

// MARK: - Scan output

/// What a background scan hands back. Carrying the typed result through the
/// detached task avoids any shared mutable state between worker and UI.
enum ScanOutput {
    case empty
    case smart(SmartScanResult)
    case largeFiles(LargeFilesScanResult)
    case duplicates(DuplicatesScanResult)
    case uninstaller(UninstallerScanResult)
    case privacy(PrivacyScanResult)
    case trash(TrashScanResult)
}

// MARK: - Scroll host

/// Top-left origin container for the scrollable page body. Without this the
/// clip view pins a short document view to the BOTTOM, which pushed every
/// page's content down and left half the window blank.
final class CleanerFlippedContainer: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Page factory

@MainActor
enum CleanerPages {
    static func make(_ category: CleanCategory,
                     presenter: CleanerWindowController) -> NSViewController {
        switch category {
        case .smart:
            return CleanerSmartPage(presenter: presenter)
        case .largeFiles:
            return CleanerLargeFilesPage(presenter: presenter)
        case .duplicates:
            return CleanerDuplicatesPage(presenter: presenter)
        case .uninstaller:
            return CleanerUninstallerPage(presenter: presenter)
        case .privacy:
            return CleanerPrivacyPage(presenter: presenter)
        case .trash:
            return CleanerTrashPage(presenter: presenter)
        }
    }
}

// MARK: - Base page

/// Shared skeleton for every cleaner page. Subclasses build cards into
/// `bodyStack` and control the footer through `setFooter`.
class CleanerBasePage: NSViewController, CleanerPage {

    private(set) weak var presenter: CleanerWindowController?

    let bodyStack = NSStackView()
    /// Flipped document view: content starts at the top and the page scrolls
    /// downward (see `buildChrome`).
    private let bodyHost = CleanerFlippedContainer()
    private let bodyScroll = NSScrollView()
    private let bannerStack = NSStackView()
    private let footerLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let primaryButton = Theme.primaryButton("开始扫描", symbol: "magnifyingglass")
    private let secondaryButton = Theme.button("取消")
    private let cancelButton = Theme.button("停止")

    /// One horizontal inset for the header, body and footer — a single value
    /// keeps every column aligned.
    static let inset: CGFloat = 26

    /// Progress → UI, throttled to ~8 Hz. A 200k-file scan must not flood the
    /// main queue with label updates.
    private var lastProgressPaint = Date.distantPast

    private var scanTask: Task<Void, Never>?
    private var deleteTask: Task<Void, Never>?
    /// The detached workers themselves — cancelling the outer Task does not
    /// propagate into them, so they are kept to kill the file walk directly.
    private var scanTaskBox: Task<ScanOutput, Never>?
    private var deleteTaskBox: Task<CleanResult, Never>?
    private var primaryAction: (() -> Void)?

    // MARK: Init

    init(presenter: CleanerWindowController) {
        self.presenter = presenter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// loadView MUST set `view` directly: NSViewController calls it (not
    /// `viewDidLoad`) when the view is first requested, and using viewDidLoad
    /// here left pages without any subviews at all.
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0,
                                    width: CleanerWindowController.pageWidth, height: 560))
        view.wantsLayer = true
        buildChrome()
    }

    // MARK: CleanerPage

    func pageDidAppear() {}
    func pageWillDisappear() {
        cancelAll()
    }

    // MARK: Chrome

    private func buildChrome() {
        // Auto Layout INSIDE a scroll view's document view does work on
        // AppKit as long as the document view is a plain view whose size is
        // driven by constraints on ONE axis (width pinned, height derived).
        // The earlier "document view must have a frame" note applied to the
        // old case where the document view was the stack itself.
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 14
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        // A NON-flipped document view is pinned to the BOTTOM of the clip
        // view, so a short page floated in the middle of the window (seen
        // live: the whole scan list sat below a blank half). The flipped
        // container makes the stack grow downward from the top edge.
        bodyScroll.documentView = bodyHost
        bodyHost.addSubview(bodyStack)
        bodyScroll.hasVerticalScroller = true
        bodyScroll.autohidesScrollers = true
        bodyScroll.drawsBackground = false
        bodyScroll.scrollerStyle = .overlay
        bodyScroll.borderType = .noBorder
        bodyScroll.translatesAutoresizingMaskIntoConstraints = false
        bodyScroll.contentView.drawsBackground = false
        bodyHost.translatesAutoresizingMaskIntoConstraints = false

        bannerStack.orientation = .vertical
        bannerStack.alignment = .leading
        bannerStack.spacing = 8
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        bannerStack.isHidden = true

        footerLabel.font = Theme.bodyMedium()
        footerLabel.textColor = .labelColor
        footerLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = Theme.caption()
        detailLabel.textColor = .tertiaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        progressBar.style = .bar
        progressBar.isIndeterminate = true
        progressBar.controlSize = .small
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.widthAnchor.constraint(equalToConstant: 140).isActive = true

        primaryButton.target = self
        primaryButton.action = #selector(primaryTapped)
        // NOTE: no Return keyEquivalent here. The cleaner window handles Esc /
        // ⌘W itself and a stray Return used to be swallowed by an unrelated
        // control; the primary action stays click-only (QA automation presses
        // it by AX title).
        secondaryButton.target = self
        secondaryButton.action = #selector(secondaryTapped)
        secondaryButton.isHidden = true
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.isHidden = true

        let footerText = NSStackView(views: [footerLabel, detailLabel])
        footerText.orientation = .vertical
        footerText.alignment = .leading
        footerText.spacing = 1

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [footerText, spacer, progressBar,
                                         cancelButton, secondaryButton, primaryButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10
        footer.translatesAutoresizingMaskIntoConstraints = false

        let separator = Theme.separator()
        let inset = Self.inset

        view.addSubview(bodyScroll)
        view.addSubview(bannerStack)
        view.addSubview(separator)
        view.addSubview(footer)
        NSLayoutConstraint.activate([
            bodyScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            bodyScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            bodyScroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                            constant: 16),
            bodyScroll.bottomAnchor.constraint(equalTo: bannerStack.topAnchor, constant: -10),

            // Width is FIXED (pageWidth) and only the leading/top edges are
            // pinned: pinning the trailing edge too would fight the fixed
            // width as soon as the window is resized.
            bodyHost.leadingAnchor.constraint(equalTo: bodyScroll.contentView.leadingAnchor),
            bodyHost.topAnchor.constraint(equalTo: bodyScroll.contentView.topAnchor),
            // The scroll view already sits inside the page inset, so the host
            // is exactly `contentWidth` wide — matching pageWidth here would
            // clip the right edge of every card.
            bodyHost.widthAnchor.constraint(equalToConstant: contentWidth),

            bodyStack.leadingAnchor.constraint(equalTo: bodyHost.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: bodyHost.trailingAnchor),
            bodyStack.topAnchor.constraint(equalTo: bodyHost.topAnchor),
            bodyStack.bottomAnchor.constraint(equalTo: bodyHost.bottomAnchor, constant: -12),

            bannerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            bannerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            bannerStack.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -10),

            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),

            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            footer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            footer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
        ])

    }

    // MARK: Body helpers

    var contentWidth: CGFloat { CleanerWindowController.pageWidth - Self.inset * 2 }

    /// Big page title + subtitle, pinned to the top of the scroll area.
    /// Returns the view: `setBody` wipes every arranged subview, so a page
    /// that restores its body after a scan must re-supply the header.
    @discardableResult
    func addHeader(_ title: String, _ subtitle: String) -> NSView {
        let header = makeCleanerHeader(title: title, subtitle: subtitle)
        addBodyView(header)
        bodyStack.setCustomSpacing(18, after: header)
        return header
    }

    /// Replaces every card in the body (scan results, permission cards …).
    /// Every view is pinned to the page width — the headers included, whose
    /// wrapping subtitle would otherwise lay out at its intrinsic (unwrapped)
    /// width and get clipped.
    func setBody(_ cards: [NSView]) {
        for view in bodyStack.arrangedSubviews {
            bodyStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for card in cards {
            bodyStack.addArrangedSubview(card)
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        }
        if bodyStack.arrangedSubviews.isEmpty {
            let empty = NSView()
            empty.heightAnchor.constraint(equalToConstant: 1).isActive = true
            bodyStack.addArrangedSubview(empty)
        }
    }

    func addBodyView(_ view: NSView) {
        bodyStack.addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
    }

    /// Fixed-height views (tables) need an explicit height in a scrolling
    /// body; the width already comes from `addBodyView`.
    func pinWidth(_ view: NSView, height: CGFloat? = nil) {
        view.translatesAutoresizingMaskIntoConstraints = false
        if let height { view.heightAnchor.constraint(equalToConstant: height).isActive = true }
    }

    /// The single body shown while a scan runs. Built ONCE per page and only
    /// hidden/shown — a placeholder created inline was left behind by the
    /// cancel path, which then called `setFooter` without touching the body.
    private var scanningCard: CardView?

    /// Shows the spinner card (and nothing else) for the duration of a scan.
    func showScanningPlaceholder(_ title: String) {
        let card = scanningCard ?? makeScanningCard()
        scanningCard = card
        if let label = card.content.arrangedSubviews.first as? NSStackView,
           let text = label.arrangedSubviews.last as? NSTextField {
            text.stringValue = title
        }
        setBody([card])
    }

    private func makeScanningCard() -> CardView {
        let card = Theme.card()
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: "正在扫描…")
        label.font = Theme.bodyMedium()
        label.textColor = .secondaryLabelColor

        let row = NSStackView(views: [spinner, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10

        let hintLabel = Theme.hint("首次扫描需要遍历缓存与日志目录，通常几秒钟；大容量磁盘会久一些。")
        hintLabel.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2 - 40)
            .isActive = true

        card.content.addArrangedSubview(row)
        card.content.addArrangedSubview(hintLabel)
        return card
    }

    func setBanners(_ views: [NSView]) {
        for view in bannerStack.arrangedSubviews {
            // The detail panel lives in the same stack — dropping it without
            // clearing the reference left `inspect()` re-adding a detached
            // view that never appeared again.
            if view === detailPanel { detailPanel = nil }
            bannerStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for view in views {
            bannerStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        }
        bannerStack.isHidden = views.isEmpty
    }

    // MARK: Inspect (detail panel)

    /// Detail panel shown between the body and the footer when a row is
    /// clicked. Pages only call `inspect(item:)` / `dismissInspect()`.
    private var detailPanel: CleanerDetailPanel?

    /// True when an AI provider is configured — the panel only then asks the
    /// model for advice.
    var allowsAIAdvice: Bool { CleanerAIService.shared.isConfigured }

    /// Opens (or refreshes) the detail panel for `item`.
    /// `onAdvice` receives the AI verdict, so a page can uncheck a
    /// "建议保留" item the user has not consciously chosen.
    func inspect(item: CleanItem,
                 onAdvice: ((UUID, CleanerAdviceInfo) -> Void)? = nil) {
        if detailPanel == nil {
            let panel = CleanerDetailPanel(width: contentWidth)
            // NO height cap: squeezing the panel made its labels draw on top
            // of each other (the "文字上下行重叠" report). The panel's text is
            // line-bounded instead (hint 2 lines, advice 4), which keeps its
            // height predictable without ever compressing a label.
            detailPanel = panel
            bannerStack.addArrangedSubview(panel)
            panel.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            bannerStack.isHidden = false
        }
        guard let detailPanel else { return }
        detailPanel.onAdviceChange = onAdvice
        // The panel GROWS when the AI answer arrives (a couple of seconds
        // later), which shoves the list down again — re-run the reveal then.
        detailPanel.onLayoutChanged = { [weak self] in self?.revealItem(id: item.id) }
        detailPanel.show(item: item, allowAI: allowsAIAdvice)
        // The panel eats ~190 pt at the bottom, so the list's tail ends up
        // clipped behind it. Scroll the inspected row into the remaining
        // viewport instead of leaving the user to find it manually.
        revealItem(id: item.id)
    }

    /// Scrolls the body (or the table inside it) so the row for `id` is
    /// fully visible above the detail panel.
    func revealItem(id: UUID) {
        // Layout of the freshly inserted panel happens on the next pass, so
        // the clip view still has its old height right now.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The panel was just inserted; force the pass so the clip view
            // already reflects the smaller viewport when we scroll.
            self.view.layoutSubtreeIfNeeded()
            // A page may host several tables (应用卸载: app list + related
            // files), so every card gets a chance before falling back.
            for card in self.fileCards(in: self.bodyStack) {
                guard let rowRect = card.reveal(id: id) else { continue }
                let rect = card.convert(rowRect, to: self.bodyStack)
                self.scrollBodyToVisible(rect)
                return
            }
            guard let row = self.rowView(for: id, in: self.bodyStack) else { return }
            self.scrollBodyToVisible(row.convert(row.bounds, to: self.bodyStack))
        }
    }

    /// Brings `rect` (in `bodyStack` coordinates) inside the visible part of
    /// the body. `scrollToVisible` alone was not enough on the 大文件 page:
    /// the scrolling host is a FLIPPED container whose height is driven by
    /// its content, so a bottom-anchored scroll landed the row UNDER the
    /// detail panel. This sets the clip view's origin explicitly instead.
    private func scrollBodyToVisible(_ rect: NSRect) {
        guard let scroll = bodyStack.enclosingScrollView,
              let clip = scroll.contentView as NSClipView? else { return }
        let visible = clip.bounds.size.height
        guard visible > 0 else { return }

        let padding: CGFloat = 12
        var originY = clip.bounds.origin.y
        let minY = rect.minY - padding
        let maxY = rect.maxY + padding
        if minY < originY {
            originY = minY
        } else if maxY > originY + visible {
            originY = maxY - visible
        }
        let maxOrigin = max(0, bodyStack.frame.height - visible)
        originY = min(max(0, originY), maxOrigin)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: originY))
        scroll.reflectScrolledClipView(clip)
    }

    private func fileCards(in view: NSView) -> [CleanerFileCard] {
        var cards: [CleanerFileCard] = []
        for sub in view.subviews {
            if let card = sub as? CleanerFileCard { cards.append(card) }
            cards.append(contentsOf: fileCards(in: sub))
        }
        return cards
    }

    private func rowView(for id: UUID, in view: NSView) -> NSView? {
        for sub in view.subviews {
            if let row = sub as? CleanerItemRow, row.itemID == id { return row }
            if let found = rowView(for: id, in: sub) { return found }
        }
        return nil
    }

    func dismissInspect() {
        guard let detailPanel else { return }
        detailPanel.removeFromSuperview()
        self.detailPanel = nil
        if bannerStack.arrangedSubviews.isEmpty { bannerStack.isHidden = true }
    }

    // MARK: Footer

    /// Footer state machine: exactly one of the buttons is actionable.
    enum FooterMode {
        case idle
        case scanning
        case deleting
        case busy
    }

    func setFooter(mode: FooterMode,
                   label: String,
                   detail: String = "",
                   primaryTitle: String? = nil,
                   primaryEnabled: Bool = true,
                   action: (() -> Void)? = nil) {
        primaryAction = action
        footerLabel.stringValue = label
        detailLabel.stringValue = detail

        primaryButton.isHidden = false
        if let primaryTitle {
            primaryButton.title = primaryTitle
        }
        primaryButton.isEnabled = primaryEnabled

        switch mode {
        case .idle:
            progressBar.isHidden = true
            progressBar.stopAnimation(nil)
            cancelButton.isHidden = true
            secondaryButton.isHidden = true
        case .scanning, .deleting:
            progressBar.isHidden = false
            progressBar.startAnimation(nil)
            cancelButton.isHidden = false
            secondaryButton.isHidden = true
            primaryButton.isHidden = true
        case .busy:
            progressBar.isHidden = false
            progressBar.startAnimation(nil)
            cancelButton.isHidden = true
            secondaryButton.isHidden = true
            primaryButton.isEnabled = false
        }
    }

    private var lastProgressShown = Date.distantPast

    func showProgress(_ progress: CleanProgress) {
        let now = Date()
        guard now.timeIntervalSince(lastProgressPaint) >= 0.12 else { return }
        // Also force a repaint after a long silence: a 44 s scan that only
        // emits every 10 items used to look frozen.
        let stale = now.timeIntervalSince(lastProgressShown) > 1.5
        guard stale || now.timeIntervalSince(lastProgressPaint) >= 0.12 else { return }
        lastProgressPaint = now
        lastProgressShown = now
        switch progress.phase {
        case .scanning:
            // Show WHAT is being measured, not just a counter — walking app
            // bundles is the slow part and a bare "已扫描 11 项" reads as hung.
            let name = (progress.currentPath as NSString).lastPathComponent
            if name.isEmpty {
                detailLabel.stringValue = "已扫描 \(progress.scannedCount) 项"
            } else {
                detailLabel.stringValue = "\(progress.scannedCount) 项 · 正在统计 \(name)"
                    + (progress.foundBytes > 0
                       ? " · 已发现 \(CleanerFormat.size(progress.foundBytes))" : "")
            }
        case .deleting:
            detailLabel.stringValue = "已完成 \(progress.completed) / \(progress.total)"
        }
    }

    // MARK: Actions

    @objc private func primaryTapped() {
        primaryAction?()
    }

    @objc private func secondaryTapped() {}

    @objc private func cancelTapped() {
        cancelAll()
        // The placeholder must go with the cancelled scan — it used to stay
        // on screen forever ("取消后它还在"). Pages with partial results put
        // their chrome back; a page with nothing to show says 已取消.
        scanningCard = nil
        let hasContent = restoreAfterScan()
        if !hasContent {
            showCancelledPlaceholder()
        }
        finishScan()
        setFooter(mode: .idle,
                  label: hasContent ? "已取消扫描" : "已取消",
                  primaryTitle: "重新扫描",
                  action: { [weak self] in self?.startScanAgain() })
    }

    /// Re-shows a page's own cards after the placeholder replaced them.
    /// Returns false when the page has nothing to show (an empty result).
    @discardableResult
    func restoreAfterScan() -> Bool { false }

    private func showCancelledPlaceholder() {
        let card = Theme.card()
        let label = NSTextField(wrappingLabelWithString:
            "已取消扫描。点击下方「重新扫描」再次查找可清理的项目。")
        label.font = Theme.body()
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2)
            .isActive = true
        card.content.addArrangedSubview(label)
        setBody([card])
    }

    /// True when the page draws its own "scanning" state instead of the
    /// shared placeholder card.
    var providesOwnScanningUI: Bool { false }

    /// Restarts the page's scan (each page implements `startScan()`).
    func startScanAgain() {}

    /// Called at the END of every scan (also after a cancel) so a page can
    /// restore the chrome its scanning placeholder replaced.
    func finishScan() {}

    // MARK: Task lifecycle

    /// Runs a synchronous scan on a utility task. `complete` is only called
    /// when the task was NOT cancelled, so a closed window never repopulates.
    func runScan(title: String,
                 work: @escaping @Sendable (@escaping @Sendable (CleanProgress) -> Void)
                    -> ScanOutput,
                 complete: @escaping @MainActor (ScanOutput) -> Void) {
        cancelAll()
        setFooter(mode: .scanning, label: title, detail: "", primaryTitle: nil, action: nil)
        // A page with nothing in it while the walk runs looked like a broken
        // window (10+ s of pure white on a big ~/Library/Caches). Pages that
        // keep their own chrome (大文件 keeps its threshold toolbar) opt out.
        if !providesOwnScanningUI { showScanningPlaceholder(title) }
        // The worker is created HERE and the outer task only awaits it:
        // created inside the outer task, a @MainActor-isolated default made
        // `Task.detached` trap at runtime (SIGTRAP in main-actor closure).
        // The hook is called from a BACKGROUND thread; hop explicitly. A
        // MainActor.assumeIsolated here is a hard trap (SIGTRAP) off-main.
        // `[weak self]` must be captured into an immutable local: Swift 6
        // rejects referencing a captured var (the weak self) from a
        // concurrently-executing closure.
        weak var page = self
        let progress: @Sendable (CleanProgress) -> Void = { update in
            Task { @MainActor in page?.showProgress(update) }
        }
        let worker = Task.detached(priority: .utility) { work(progress) }
        scanTaskBox = worker
        scanTask = Task { [weak self] in
            let output = await worker.value
            // A cancelled task must never repopulate a page that is going away.
            guard !worker.isCancelled, let self else { return }
            scanTaskBox = nil
            complete(output)
            finishScan()
        }
    }

    /// Runs a synchronous deletion on a user-initiated task.
    func runDelete(title: String,
                   work: @escaping @Sendable (@escaping @Sendable (CleanProgress) -> Void)
                    -> CleanResult,
                   complete: @escaping @MainActor (CleanResult) -> Void) {
        cancelAll()
        setFooter(mode: .deleting, label: title, detail: "")
        weak var page = self
        let progress: @Sendable (CleanProgress) -> Void = { update in
            Task { @MainActor in page?.showProgress(update) }
        }
        let worker = Task.detached(priority: .userInitiated) { work(progress) }
        deleteTaskBox = worker
        deleteTask = Task { [weak self] in
            let result = await worker.value
            guard !worker.isCancelled, let self else { return }
            deleteTaskBox = nil
            complete(result)
        }
    }

    func cancelAll() {
        scanTask?.cancel()
        scanTask = nil
        deleteTask?.cancel()
        deleteTask = nil
        scanTaskBox?.cancel()
        scanTaskBox = nil
        deleteTaskBox?.cancel()
        deleteTaskBox = nil
    }

    // MARK: Confirmation

    func confirm(title: String,
                 items: [CleanItem],
                 note: String? = nil) -> Bool {
        let direct = items.contains { $0.policy == .direct }
        let trash = items.contains { $0.policy == .trash }
        let bytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        return CleanerConfirm.ask(window: presenter?.hostWindow,
                                  title: title,
                                  count: items.count,
                                  bytes: bytes,
                                  hasDirect: direct,
                                  hasTrash: trash,
                                  irreversibleNote: note)
    }

    func toast(_ message: String, symbol: String = "checkmark.circle.fill") {
        CaptureToast.shared.show(message, symbol: symbol, duration: 2.2)
    }

    /// Clears the detail panel whenever the body is rebuilt, so a stale path
    /// never describes a row that is already deleted.
    func resetInspect() {
        dismissInspect()
    }
}

