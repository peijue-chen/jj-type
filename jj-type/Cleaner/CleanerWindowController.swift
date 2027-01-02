//
//  CleanerWindowController.swift
//  jj-type
//
//  The cleaner window: System-Settings-style sidebar (five categories) plus a
//  content area that hosts one page at a time. The controller owns the scan /
//  delete tasks so switching pages or closing the window always cancels work
//  in flight, and it drops every page on close (memory policy — same as the
//  dev-tool window).
//

import AppKit

/// One cleaner page. Pages are plain NSViewControllers that receive the
/// presenter so they can own tasks and drive the footer.
protocol CleanerPage: NSViewController {
    func pageDidAppear()
    func pageWillDisappear()
}

final class CleanerWindowController: NSWindowController, NSWindowDelegate {

    /// Explicit frame persistence (TranslationWindow / DevTool pattern).
    private static let frameKey = "jjtype.cleanerWindowFrame"

    /// Fired when the window is closed: the AppDelegate owner nils its
    /// reference so pages, scan results and tasks all deallocate.
    var onClosed: (() -> Void)?

    private static let sidebarWidth: CGFloat = 196
    private static let contentWidth: CGFloat = 720

    private let sidebar = NSVisualEffectView()
    private let sidebarRowsContainer = FlippedContainerView()
    private let sidebarScroll = LayoutReportingScrollView()
    private var sidebarRows: [SettingsSidebarRowView] = []
    private let diskUsage = CleanerDiskUsageView()

    private let contentContainer = FlippedContainerView()
    /// Plain container: the active page is its only child and is pinned to all
    /// four edges. (An NSStackView here collapsed the page to zero height.)
    private let pageStack = NSView()
    private let emptyStateLabel = NSTextField(wrappingLabelWithString: "")

    private weak var currentPageView: NSView?
    private var pageCache: [CleanCategory: NSViewController] = [:]
    private var selectedCategory: CleanCategory = .smart

    /// Page content width handed to every page (content area minus margins).
    static var pageWidth: CGFloat { contentWidth }

    /// The window a confirmation alert should be attached to.
    var hostWindow: NSWindow? { window }

    convenience init() {
        let content = CleanerView(frame: NSRect(x: 0, y: 0,
                                                width: 196 + 720,
                                                height: 620))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 清理"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // `.normal` like the translation window (2026-12-31): `.floating` kept
        // the scan on top of every browser/editor window. ⌥C's present() still
        // activates the app to raise a buried window.
        window.level = .normal
        // Stays on the Space it was opened on (⌥C's present() activates the app,
        // so .moveToActiveSpace still summons it to the current Space).
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        // Pages lay their cards out at a fixed 720 pt (CleanerWindowController
        // .pageWidth); a narrower window would clip them, so the minimum
        // width equals the sidebar plus that content width.
        window.minSize = NSSize(width: 196 + 720, height: 560)

        self.init(window: window)
        window.delegate = self
        window.contentViewController = NSViewController()
        window.contentViewController?.view = content
        content.controller = self
        buildLayout(in: content)

        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 100, savedRect.height > 100 {
            // `setFrame` ignores `minSize` (that only constrains USER resizing),
            // so a frame saved by an older build — with a smaller minimum —
            // restored a window too narrow to fit the fixed-width pages, and
            // the whole window rendered blank.
            var rect = savedRect
            rect.size.width = max(rect.width, window.minSize.width)
            rect.size.height = max(rect.height, window.minSize.height)
            window.setFrame(rect, display: false)
        } else {
            window.center()
        }
        Self.clampFrameToVisibleScreen(window)

        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.saveFrame() }
            }
        }
    }

    // MARK: - Public API

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // Capacity changes while the window is closed — always re-read it on
        // open so the sidebar never shows a stale figure.
        diskUsage.refresh()
        selectCategory(selectedCategory)
    }

    /// Single close path (Esc / ⌘W / hotkey toggle).
    func closeAndRelease() {
        tearDown()
        window?.orderOut(nil)
        onClosed?()
    }

    func windowWillClose(_ notification: Notification) {
        tearDown()
        // Deferred: deallocating the window inside windowWillClose recurses
        // into the close machinery.
        DispatchQueue.main.async { [weak self] in self?.onClosed?() }
    }

    // MARK: - Layout

    private func buildLayout(in view: NSView) {
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .followsWindowActiveState
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sidebar)

        let rowsHeight = CGFloat(CleanCategory.allCases.count) * SettingsSidebarRowView.rowHeight
        sidebarRowsContainer.frame = NSRect(x: 0, y: 0,
                                            width: Self.sidebarWidth,
                                            height: rowsHeight)
        sidebarScroll.documentView = sidebarRowsContainer
        sidebarScroll.hasVerticalScroller = true
        sidebarScroll.autohidesScrollers = true
        sidebarScroll.drawsBackground = false
        sidebarScroll.borderType = .noBorder
        sidebarScroll.translatesAutoresizingMaskIntoConstraints = false
        sidebarScroll.onLayout = { [weak self] in self?.layoutSidebarRows() }
        sidebarScroll.contentView.postsBoundsChangedNotifications = true
        sidebar.addSubview(sidebarScroll)

        var rows: [SettingsSidebarRowView] = []
        for category in CleanCategory.allCases {
            // Per-category gradient: five distinguishable places in the nav
            // (the CleanMyMac sidebar reads as a colour-coded list).
            let row = SettingsSidebarRowView(title: category.title,
                                             symbol: category.symbol,
                                             colors: category.colors) {
                [weak self] in self?.selectCategory(category)
            }
            row.toolTip = category.subtitle
            rows.append(row)
            sidebarRowsContainer.addSubview(row)
        }
        sidebarRows = rows

        let brandRow = makeCleanerSidebarHeader()
        sidebar.addSubview(brandRow)
        sidebar.addSubview(diskUsage)

        pageStack.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(pageStack)
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentContainer)

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: view.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),

            brandRow.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 18),
            brandRow.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor,
                                               constant: -10),
            brandRow.topAnchor.constraint(equalTo: sidebar.safeAreaLayoutGuide.topAnchor,
                                          constant: 6),

            sidebarScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            sidebarScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            sidebarScroll.topAnchor.constraint(equalTo: brandRow.bottomAnchor, constant: 14),
            sidebarScroll.heightAnchor.constraint(equalToConstant: rowsHeight),

            diskUsage.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            diskUsage.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            diskUsage.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8),

            contentContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: view.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            pageStack.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            pageStack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            pageStack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            pageStack.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])

        emptyStateLabel.stringValue = "选择左侧的清理项开始"
        emptyStateLabel.font = Theme.body()
        emptyStateLabel.textColor = .tertiaryLabelColor
        emptyStateLabel.alignment = .center
        emptyStateLabel.isHidden = true
        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(emptyStateLabel)
        NSLayoutConstraint.activate([
            emptyStateLabel.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: contentContainer.centerYAnchor),
        ])
    }

    /// The sidebar rows are frame-positioned inside a scrolling document view
    /// (Auto Layout cannot drive a scroll view's document size).
    private func layoutSidebarRows() {
        let width = max(Self.sidebarWidth - 20, sidebarScroll.contentView.bounds.width)
        let height = CGFloat(sidebarRows.count) * SettingsSidebarRowView.rowHeight
        if sidebarRowsContainer.frame.size != NSSize(width: width, height: height) {
            sidebarRowsContainer.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }
        for (index, row) in sidebarRows.enumerated() {
            row.frame = NSRect(x: 0,
                               y: CGFloat(index) * SettingsSidebarRowView.rowHeight,
                               width: width,
                               height: SettingsSidebarRowView.rowHeight)
            row.setSelected(CleanCategory.allCases[index] == selectedCategory)
        }
    }

    // MARK: - Navigation

    private func selectCategory(_ category: CleanCategory) {
        guard !isTearingDown else { return }
        selectedCategory = category
        layoutSidebarRows()

        if let current = pageCache[category] {
            swap(to: current)
            (current as? CleanerPage)?.pageDidAppear()
            return
        }

        let page: NSViewController = CleanerPages.make(category, presenter: self)
        pageCache[category] = page
        swap(to: page)
        (page as? CleanerPage)?.pageDidAppear()
    }

    private func swap(to page: NSViewController) {
        for view in pageStack.subviews {
            view.removeFromSuperview()
        }
        // Direct child + 4-edge pins instead of an NSStackView: a page fills
        // the content area exactly, and NSStackView's hidden-view reflow can
        // never leave the page at zero height.
        let view = page.view
        view.translatesAutoresizingMaskIntoConstraints = false
        pageStack.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: pageStack.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: pageStack.trailingAnchor),
            view.topAnchor.constraint(equalTo: pageStack.topAnchor),
            view.bottomAnchor.constraint(equalTo: pageStack.bottomAnchor),
        ])
        CleanerLog.note("swap \(type(of: view)) subviews=\(view.subviews.count) "
                        + "stack=\\(pageStack.frame) page=\\(view.frame)")
        currentPageView = view
    }

    // MARK: - Teardown

    private var isTearingDown = false

    private func tearDown() {
        isTearingDown = true
        for page in pageCache.values {
            (page as? CleanerPage)?.pageWillDisappear()
        }
        pageCache.removeAll()
        for view in pageStack.subviews { view.removeFromSuperview() }
        currentPageView = nil
        isTearingDown = false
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
    }
}

/// Esc / ⌘W close the window and release its pages.
private final class CleanerView: NSView {
    fileprivate weak var controller: CleanerWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            controller?.closeAndRelease()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), event.keyCode == 13 || event.keyCode == 12 { // W / Q
            controller?.closeAndRelease()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
