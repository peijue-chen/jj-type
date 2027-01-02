//
//  AppDelegate.swift
//  jj-type
//
//  Menu-bar app lifecycle: status item, hotkeys, capture → AI → result pipeline.
//

import AppKit
import Carbon

final class AppDelegate: NSObject, NSApplicationDelegate {
    override init() {
        let store = SettingsStore()
        settingsStore = store
        hotkeyManager = HotkeyManager()
        vaultManager = VaultManager(store: store)
        super.init()
    }

    private var statusItem: NSStatusItem?

    private let settingsStore: SettingsStore
    private let hotkeyManager: HotkeyManager
    private let vaultManager: VaultManager
    private let textCapture = TextCaptureService()
    private let aiClient = AIClient()
    private let captureOverlay = CaptureOverlayController()
    private let keepAwake = KeepAwakeService()
    private let inputSourceKeeper = InputSourceKeeper.shared
    private let netWatch = NetWatchService.shared

    private var resultPanel: ResultPanelController?
    private var translationWindow: TranslationWindowController?
    private var launcherWindow: LauncherWindowController?
    private var settingsWindow: SettingsWindowController?
    private var clipboardPanel: ClipboardHistoryPanelController?
    private var qrWindow: QRWindowController?
    private var devToolWindow: DevToolWindowController?
    private var apiWindow: APIWindowController?
    private var cleanerWindow: CleanerWindowController?
    private var downloadWindow: DownloadWindowController?
    private var noteWindow: NoteWindowController?
    private var snippetPanel: SnippetPanelController?
    private var pdfToolWindow: PDFToolWindowController?
    private var imageBatchWindow: ImageBatchWindowController?
    private var historyPanel: TranslationHistoryPanelController?
    /// Holds the create/unlock sheet while it is on screen.
    private var vaultSheet: NSWindowController?
    private var inFlightTask: Task<Void, Never>?
    /// Source text of the last successful ⌥+E capture — the input for the
    /// result panel's AI quick actions.
    private var lastCapturedSourceText: String?
    /// Context for the result panel's follow-up conversation: the source and
    /// displayed result of the current flow, plus the Q&A accumulated for it.
    private var followUpContext: (source: String, result: String)?
    private var followUpHistory: [AIClient.Message] = []
    private var followUpTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        FinderTerminal.note("didFinishLaunching frontmost="
            + (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"))
        resultPanel = ResultPanelController()
        resultPanel?.onQuickAction = { [weak self] action in
            self?.runQuickAction(action)
        }
        resultPanel?.onGenerateQR = { [weak self] in
            self?.generateQRFromSelection()
        }
        resultPanel?.onFollowUp = { [weak self] question in
            self?.runFollowUp(question)
        }
        resultPanel?.onDismissed = { [weak self] in
            self?.followUpTask?.cancel()
            self?.followUpTask = nil
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        SystemMonitor.shared.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.configureStatusIcon() }
        }
        SystemMonitor.shared.reload()
        configureStatusIcon()
        rebuildStatusMenu()

        // Register global hotkeys IMMEDIATELY after the status item — a fresh
        // install (or a moved app) runs slower first-launch steps later in
        // this method (permission prompts, guides, index load, Finder probe),
        // and deferring registration made every shortcut feel dead until they
        // finished. The dispatch callbacks attach a few lines below; a hotkey
        // pressed in that millisecond window is simply a no-op.
        reregisterHotkeys()

        settingsStore.onProvidersChanged = { [weak self] in
            MainActor.assumeIsolated { self?.rebuildStatusMenu() }
        }
        settingsStore.onHotkeyChanged = { [weak self] in
            MainActor.assumeIsolated {
                self?.reregisterHotkeys()
            }
        }
        // Launch items carry their own hotkey AND feed the status menu, so one
        // callback drives both.
        settingsStore.onLaunchItemsChanged = { [weak self] in
            MainActor.assumeIsolated {
                self?.reregisterHotkeys()
            }
        }
        settingsStore.onVaultsChanged = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Keeps the vnode watchers and the records in sync (an edit may
                // have renamed the image file).
                self.vaultManager.vaultsDidChange()
                self.rebuildStatusMenu()
                // Rows are rebuilt on the next run-loop turn: the change may
                // have come from a control inside one of those rows (auto-lock
                // popup), and tearing the row down inside its own action is
                // asking for trouble.
                Task { @MainActor in self.settingsWindow?.refreshVaultSection() }
            }
        }
        // Settings backup import: every cached store must be re-read and the
        // menu / hotkeys / pages refreshed.
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsImported(_:)),
            name: .jjTypeSettingsImported, object: nil)
        // Vaults: mount-state changes rebuild the menu and the settings page.
        // `start()` reconciles images mounted in an earlier session (or from
        // Finder) and installs the auto-lock triggers.
        vaultManager.onChange = { [weak self] in
            guard let self else { return }
            self.rebuildStatusMenu()
            Task { @MainActor in self.settingsWindow?.refreshVaultSection() }
            // Locked/unlocked vaults must immediately (dis)appear from the
            // web listing: the share snapshot re-resolves every vault item.
            ShareService.shared.vaultStateDidChange()
        }
        vaultManager.start()
        // LAN sharing: starts the HTTP server when the user left it enabled.
        ShareService.shared.configure(vaultManager: vaultManager)
        NotificationCenter.default.addObserver(
            self, selector: #selector(shareServiceChanged),
            name: .shareServiceChanged, object: nil)
        Task { @MainActor in await ShareService.shared.startIfNeeded() }
        // Keep-awake: one callback drives both the menu section and the status
        // icon (active state swaps the symbol; timed state counts down).
        keepAwake.onChanged = { [weak self] in
            self?.refreshKeepAwakeUI()
        }
        // Network watchdog: starts itself when the saved config is enabled.
        netWatch.onStatusChanged = { [weak self] in
            MainActor.assumeIsolated { self?.rebuildStatusMenu() }
        }
        netWatch.configure(store: settingsStore)
        // Clipboard recording runs for the whole session; the panel reads the
        // current entries each time it opens.
        ClipboardHistoryService.shared.start()
        // Downloads resume in the background: instantiating the manager
        // restores tasks.json, re-queues tasks left queued by the previous
        // session and starts its refresh tick. Without this the manager only
        // came alive when the download window was first opened, so queued
        // tasks sat untouched after a relaunch.
        _ = DownloadManager.shared
        DownloadNotifier.shared.configure()
        DownloadNotifier.shared.onOpenDownloader = { [weak self] in
            MainActor.assumeIsolated { self?.downloaderWindowIfNeeded().present() }
        }

        // Input-source keeper: restores the saved preference and starts the
        // observers. It stays inert unless the target input source is actually
        // installed AND enabled — refreshStatus() decides that.
        inputSourceKeeper.onChanged = { [weak self] in
            MainActor.assumeIsolated { self?.rebuildStatusMenu() }
        }
        inputSourceKeeper.setTarget(settingsStore.inputSourceKeeperTarget)
        inputSourceKeeper.setMode(settingsStore.inputSourceKeeperMode)
        if settingsStore.inputSourceKeeperEnabled {
            inputSourceKeeper.setEnabled(true)
        } else {
            inputSourceKeeper.refreshStatus()
        }
        // Re-scan when the app is activated: the user may have just installed
        // or enabled the target IME in System Settings. A status change fires
        // onChanged, which rebuilds the menu. Async hop, not assumeIsolated —
        // see InputSourceKeeper.installObserversIfNeeded(). The menu is also
        // rebuilt here because its permission rows are conditional: a grant
        // made in System Settings must drop its guide row on the way back.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.inputSourceKeeper.refreshStatus()
                self?.rebuildStatusMenu()
            }
        }

        // PopClip-style selection bar (utils-7): appears on drag-selection.
        let selectionBar = SelectionActionBarController.shared
        selectionBar.actionsProvider = { [weak self] in
            self?.settingsStore.aiActions ?? []
        }
        selectionBar.blockedBundleIDs = { [weak self] in
            Set(self?.settingsStore.selectionBarBlockedApps ?? [])
        }
        selectionBar.onQuickAction = { [weak self] action, text in
            self?.lastCapturedSourceText = text
            self?.runQuickAction(action)
        }
        selectionBar.onGenerateQR = { [weak self] text in
            self?.generateAndPinQR(text)
        }
        if settingsStore.selectionBarEnabled {
            // The bar itself needs no grant (global MOUSE monitors are free),
            // but reading the selection via AX does — surface the reason
            // instead of failing silently when the grant is missing.
            selectionBar.setEnabled(true)
            if !AccessibilityPermission.isGranted {
                requestAccessibilityIfNeeded()
            }
        }

        hotkeyManager.onTranslate = { [weak self] in
            MainActor.assumeIsolated { self?.runTranslationWindowFlow() }
        }
        hotkeyManager.onCorrectAndTranslate = { [weak self] in
            MainActor.assumeIsolated { self?.runPipeline(mode: .correctAndTranslate) }
        }
        hotkeyManager.onCapture = { [weak self] in
            MainActor.assumeIsolated { self?.runCaptureFlow() }
        }
        hotkeyManager.onLauncher = { [weak self] in
            MainActor.assumeIsolated { self?.toggleLauncher() }
        }
        hotkeyManager.onClipboardHistory = { [weak self] in
            MainActor.assumeIsolated { self?.toggleClipboardHistory() }
        }
        hotkeyManager.onColorPicker = { [weak self] in
            MainActor.assumeIsolated { self?.runColorPickerFlow() }
        }
        hotkeyManager.onQRCode = { [weak self] in
            MainActor.assumeIsolated { self?.toggleQRWindow() }
        }
        hotkeyManager.onDevTool = { [weak self] in
            MainActor.assumeIsolated { self?.toggleDevToolWindow() }
        }
        hotkeyManager.onCleaner = { [weak self] in
            MainActor.assumeIsolated { self?.toggleCleanerWindow() }
        }
        hotkeyManager.onSelectionBar = { [weak self] in
            MainActor.assumeIsolated { self?.runSelectionBarFlow() }
        }
        hotkeyManager.onRecording = { [weak self] in
            MainActor.assumeIsolated { self?.toggleRecording() }
        }
        hotkeyManager.onDownloader = { [weak self] in
            MainActor.assumeIsolated { self?.toggleDownloaderWindow() }
        }
        hotkeyManager.onPastePlainText = { [weak self] in
            MainActor.assumeIsolated { self?.pastePlainTextFromClipboard() }
        }
        hotkeyManager.onAPIClient = { [weak self] in
            MainActor.assumeIsolated { self?.toggleAPIWindow() }
        }
        hotkeyManager.onLaunchItem = { [weak self] slot in
            MainActor.assumeIsolated { self?.openLaunchItem(slot: slot) }
        }
        hotkeyManager.onWindowAction = { [weak self] action in
            MainActor.assumeIsolated { self?.performWindowAction(action) }
        }
        hotkeyManager.onWindowCapture = { [weak self] in
            MainActor.assumeIsolated { self?.captureWindowUnderPointer() }
        }
        hotkeyManager.onScrollingCapture = { [weak self] in
            MainActor.assumeIsolated { self?.runCaptureFlow(scrollingArmed: true) }
        }
        hotkeyManager.onNotes = { [weak self] in
            MainActor.assumeIsolated { self?.toggleNoteWindow() }
        }
        hotkeyManager.onSnippets = { [weak self] in
            MainActor.assumeIsolated { self?.toggleSnippetPanel() }
        }
        hotkeyManager.onPDFTool = { [weak self] in
            MainActor.assumeIsolated { self?.togglePDFToolWindow() }
        }
        hotkeyManager.onImageBatch = { [weak self] in
            MainActor.assumeIsolated { self?.toggleImageBatchWindow() }
        }
        hotkeyManager.onVoiceInput = { [weak self] in
            MainActor.assumeIsolated { self?.toggleVoiceInput() }
        }

        // Update checker: daily automatic check + manual check from Settings →
        // 通用. State changes rebuild the menu (new-version row).
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateStateChanged(_:)),
            name: UpdateChecker.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemMonitorChanged(_:)),
            name: .jjTypeSystemMonitorChanged, object: nil)
        UpdateChecker.shared.autoCheckIfNeeded()

        captureOverlay.onFinish = { [weak self] image, copied in
            self?.saveCapturedImage(image, alsoCopied: copied)
        }
        captureOverlay.onAIVision = { [weak self] image, task in
            MainActor.assumeIsolated { self?.runScreenshotVision(image, task: task) }
        }
        captureOverlay.onTranslateRecognizedText = { [weak self] text, point in
            MainActor.assumeIsolated { self?.runScreenshotTranslate(text, near: point) }
        }
        // Recording settings are read at record time; the overlay never owns
        // the store.
        let recordingStore = settingsStore
        captureOverlay.recordingConfigurationProvider = {
            recordingStore.recordingConfiguration
        }
        captureOverlay.onRecordingFinish = { [weak self] url, mode in
            self?.handleRecordingFinished(url, mode: mode)
        }
        captureOverlay.onRecordingError = { message in
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "录屏失败"
            alert.informativeText = message
            alert.runModal()
        }
        captureOverlay.onRecordingWarning = { message in
            CaptureToast.shared.show(message,
                                     symbol: "exclamationmark.triangle", duration: 3)
        }
        // The status menu title flips between 录屏 / 停止录屏.
        captureOverlay.onRecordingStateChanged = { [weak self] in
            self?.rebuildStatusMenu()
        }

        // Pinned images save through their right-click menu, to the same place.
        let store = settingsStore
        PinWindowController.saveSettings = {
            (directory: store.captureSaveDirectory, format: store.captureFormat)
        }

        // LSUIElement apps get no main menu — install one with a standard Edit menu
        // so ⌘V/⌘C/⌘X/⌘A/⌘Z work in text fields (B2 fix; the menu itself stays invisible).
        installMainMenu()

        // Finder toolbar clicks on the running app arrive as a reopen event.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleReopenEvent(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication))

        if !AccessibilityPermission.isGranted && !settingsStore.accessibilityGuidedShown {
            settingsStore.accessibilityGuidedShown = true
            requestAccessibilityIfNeeded()
        }

        // Cold launch via a Finder toolbar click (app was not running): same
        // detection, no desktop fallback — at login Finder is frontmost with
        // no open windows and that must never spawn a terminal.
        FinderTerminal.handleLaunch(coldLaunch: true)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// Finder toolbar click on the RUNNING app: LaunchServices sends a reopen
    /// (rapp) event; the LSUIElement app never activates, so Finder stays
    /// frontmost and FinderTerminal can detect the toolbar context. ⌥-click
    /// opens settings instead (go2shell parity).
    func applicationShouldHandleReopen(_ application: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        FinderTerminal.note("reopen (delegate) received visible=\(flag ? 1 : 0)")
        handleReopen()
        return true
    }

    /// A raw `kAEReopenApplication` handler is installed as well: for an
    /// LSUIElement app with no windows the delegate callback has been
    /// observed not to arrive at all, and the click then silently does
    /// nothing. AppKit's own handler stays in place, so the event can be
    /// delivered twice — FinderTerminal's 0.5 s debounce collapses that.
    @objc private func handleReopenEvent(_ event: NSAppleEventDescriptor,
                                         withReply reply: NSAppleEventDescriptor) {
        FinderTerminal.note("reopen (raw AE) received")
        handleReopen()
    }

    private func handleReopen() {
        if NSEvent.modifierFlags.contains(.option) {
            openSettings()
            settingsWindow?.selectTerminalSection()
        } else {
            FinderTerminal.handleLaunch(coldLaunch: false)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Flush any half-typed settings field before the process goes away; a
        // text field only reports back on Return / focus loss.
        settingsWindow?.commitPendingEdits()
        // Carbon hotkeys are released with the process; nothing to clean up manually.
        // caffeinate children are NOT killed with their parent — stop them here.
        keepAwake.shutdown()
        // A recording in progress must be finalized before the writer's process
        // goes away, or the file is left truncated.
        captureOverlay.shutdownRecordingForQuit()
        // Mounted vaults stay mounted after the process dies; eject them while
        // we still can (the system only unmounts at logout).
        vaultManager.shutdownOnQuit()
        // Stop the watchdog timer so no probe fires during teardown. An outage
        // in progress is preserved: quitting (or relaunching after an update)
        // mid-outage must not restart the 断网判定 countdown on the next launch.
        netWatch.stop(preservingOutage: true)
        // Never let a voice outlive the app.
        SpeechService.shared.stop()
        SpeechInputService.shared.cancel()
        // A half-typed note is flushed to disk on the way out.
        noteWindow?.prepareForQuit()
        // Same reason: the newest copy is still inside the 0.3 s coalescing window.
        ClipboardHistoryService.shared.flushPendingWrites()
    }

    // MARK: - Main menu (Edit shortcuts for text fields)

    /// Builds an invisible main menu whose Edit submenu provides the standard
    /// text-editing key equivalents through the responder chain.
    private func installMainMenu() {
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let editMenuItem = NSMenuItem()
        editMenuItem.submenu = editMenu
        let mainMenu = NSMenu()
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }

    // MARK: - Status menu

    /// Brand "JJ▮" template image (adapts to light/dark menu bar) with a
    /// bulletproof text fallback: nil image OR zero-size → visible "文A" title.
    private func configureStatusIcon() {
        guard let statusItem, let button = statusItem.button else { return }
        let monitorText = SystemMonitor.shared.displayText
        statusItem.length = monitorText.isEmpty
            ? NSStatusItem.squareLength
            : NSStatusItem.variableLength
        // While keep-awake is on, the icon swaps to a coffee cup — a
        // glance-level "this Mac will not sleep" indicator that needs no menu.
        let symbol: NSImage?
        if keepAwake.isActive {
            symbol = NSImage(systemSymbolName: "cup.and.saucer.fill",
                             accessibilityDescription: "JJType 防休眠")
                ?? NSImage(systemSymbolName: "cup.and.saucer",
                           accessibilityDescription: "JJType 防休眠")
            symbol?.isTemplate = true
        } else {
            symbol = Theme.menuBarImage()
        }
        button.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        if let symbol, symbol.size.width > 0, symbol.size.height > 0 {
            button.imageScaling = .scaleProportionallyDown
            button.image = symbol
            button.imagePosition = monitorText.isEmpty ? .imageOnly : .imageLeading
            button.imageHugsTitle = true
            button.title = monitorText
        } else {
            button.image = nil
            button.title = monitorText.isEmpty ? "文A" : "文A \(monitorText)"
        }
        button.toolTip = monitorText.isEmpty ? "JJType" : "JJType · \(monitorText)"
    }

    private var isRebuildingStatusMenu = false

    private func rebuildStatusMenu() {
        guard let statusItem else { return }
        // Building the vault submenu reconciles the list with the filesystem,
        // which can fire onVaultsChanged re-entrantly.
        guard !isRebuildingStatusMenu else { return }
        isRebuildingStatusMenu = true
        defer { isRebuildingStatusMenu = false }
        let menu = NSMenu()

        menu.addItem(aiProviderMenuItem())

        menu.addItem(.separator())
        menu.addItem(withTitle: "启动器  \(settingsStore.launcherHotkey.displayText)",
                     action: #selector(openLauncherMenu), keyEquivalent: "").target = self
        menu.addItem(withTitle: "截图  \(settingsStore.captureHotkey.displayText)",
                     action: #selector(startCapture), keyEquivalent: "").target = self
        menu.addItem(withTitle: "窗口截图  \(settingsStore.windowCaptureHotkey.displayText)",
                     action: #selector(captureWindowUnderPointer), keyEquivalent: "").target = self
        menu.addItem(withTitle: "滚动截图  \(settingsStore.scrollingCaptureHotkey.displayText)",
                     action: #selector(startScrollingCapture), keyEquivalent: "").target = self
        menu.addItem(withTitle: captureOverlay.isRecordingActive
                     ? "停止录屏"
                     : "录屏  \(settingsStore.recordingHotkey.displayText)",
                     action: #selector(toggleRecording), keyEquivalent: "").target = self
        menu.addItem(withTitle: "语音输入  \(settingsStore.voiceInputHotkey.displayText)",
                     action: #selector(toggleVoiceInput), keyEquivalent: "").target = self
        menu.addItem(withTitle: "取色  \(settingsStore.colorPickerHotkey.displayText)",
                     action: #selector(openColorPicker), keyEquivalent: "").target = self
        menu.addItem(withTitle: "剪贴板历史  \(settingsStore.clipboardHotkey.displayText)",
                     action: #selector(openClipboardHistory), keyEquivalent: "").target = self
        menu.addItem(withTitle: "粘贴为纯文本  \(settingsStore.pastePlainTextHotkey.displayText)",
                     action: #selector(pastePlainTextFromMenu), keyEquivalent: "").target = self
        menu.addItem(moreToolsMenuItem())
        menu.addItem(windowMenuItem())
        menu.addItem(keepAwakeMenuItem())
        menu.addItem(inputSourceMenuItem())
        menu.addItem(netWatchMenuItem())
        menu.addItem(vaultMenuItem())
        menu.addItem(shareMenuItem())

        if !settingsStore.launchItems.isEmpty {
            let parent = NSMenuItem(title: "快捷启动", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for item in settingsStore.launchItems {
                let title = item.hotkey.map { "\(item.name)  \($0.displayText)" } ?? item.name
                let entry = NSMenuItem(title: title, action: #selector(openLaunchItemMenu(_:)),
                                       keyEquivalent: "")
                entry.target = self
                entry.representedObject = item.id
                if let icon = item.icon {
                    icon.size = NSSize(width: 16, height: 16)
                    entry.image = icon
                }
                submenu.addItem(entry)
            }
            parent.submenu = submenu
            menu.addItem(parent)
        }

        menu.addItem(.separator())
        if case .available(let version, let url) = UpdateChecker.shared.state {
            let update = NSMenuItem(title: "有新版本 \(version) 可下载",
                                    action: #selector(openUpdateRelease(_:)), keyEquivalent: "")
            update.target = self
            update.representedObject = url
            update.image = NSImage(systemSymbolName: "arrow.down.circle.fill",
                                   accessibilityDescription: nil)
            menu.addItem(update)
        }
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        // Guides appear only while their grant is missing, so an authorized
        // machine gets a clean menu. Automation has no silent preflight (any
        // check is a live probe that may prompt), so its row always stays.
        if !AccessibilityPermission.isGranted {
            menu.addItem(withTitle: "辅助功能权限引导", action: #selector(openAccessibilityGuide),
                         keyEquivalent: "").target = self
        }
        if !ScreenCapturePermission.isGranted {
            menu.addItem(withTitle: "屏幕录制权限引导", action: #selector(openScreenCaptureGuide),
                         keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "自动化权限引导", action: #selector(openAutomationGuide),
                     keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 jj-type", action: #selector(quit), keyEquivalent: "q").target = self

        statusItem.menu = menu
    }

    @objc private func selectProvider(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        settingsStore.setActiveProvider(id: id)
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(store: settingsStore, vaultManager: vaultManager)
        }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Vaults (encrypted APFS images)

    private func vaultMenuItem() -> NSMenuItem {
        // Cheap existence checks keep the menu honest about external deletions
        // (the vnode watchers catch most of them; this is the belt-and-braces
        // path for e.g. a network volume that never delivered an event).
        vaultManager.reconcileFiles()
        let parent = NSMenuItem(title: "保险箱", action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        if settingsStore.vaults.isEmpty {
            let hint = NSMenuItem(title: "尚未创建保险箱", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            submenu.addItem(hint)
        } else {
            for vault in settingsStore.vaults {
                let mounted = vaultManager.isMounted(vault)
                let exists = FileManager.default.fileExists(atPath: vault.imagePath)
                let state = mounted ? "已解锁" : (exists ? "已锁定" : "文件缺失")
                let item = NSMenuItem(title: "\(vault.name)    \(state)",
                                      action: #selector(toggleVaultMenu(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = vault.id
                item.image = NSImage(systemSymbolName: mounted ? "lock.open.fill" : "lock.fill",
                                     accessibilityDescription: nil)
                submenu.addItem(item)
            }

            let unlocked = settingsStore.vaults.filter { vaultManager.isMounted($0) }
            if !unlocked.isEmpty {
                let importParent = NSMenuItem(title: "导入文件夹…", action: nil, keyEquivalent: "")
                let importMenu = NSMenu()
                for vault in unlocked {
                    let entry = NSMenuItem(title: vault.name,
                                           action: #selector(importFolderIntoVault(_:)),
                                           keyEquivalent: "")
                    entry.target = self
                    entry.representedObject = vault.id
                    importMenu.addItem(entry)
                }
                importParent.submenu = importMenu
                submenu.addItem(importParent)
            }
            submenu.addItem(.separator())
        }

        submenu.addItem(withTitle: "新建保险箱…", action: #selector(createVault),
                        keyEquivalent: "").target = self
        submenu.addItem(withTitle: "保险箱设置…", action: #selector(openVaultSettings),
                        keyEquivalent: "").target = self
        parent.submenu = submenu
        return parent
    }

    private func vault(with sender: NSMenuItem) -> Vault? {
        guard let id = sender.representedObject as? UUID else { return nil }
        return settingsStore.vaults.first { $0.id == id }
    }

    @objc private func toggleVaultMenu(_ sender: NSMenuItem) {
        guard let vault = vault(with: sender) else { return }
        if vaultManager.isMounted(vault) {
            VaultActions.lock(vault, manager: vaultManager)
        } else {
            presentVaultUnlock(vault)
        }
    }

    @objc private func importFolderIntoVault(_ sender: NSMenuItem) {
        guard let vault = vault(with: sender) else { return }
        VaultImportFlow.run(vault: vault, manager: vaultManager)
    }

    @objc private func createVault() {
        vaultSheet = nil
        let sheet = VaultCreateSheet(store: settingsStore, manager: vaultManager)
        sheet.onClose = { [weak self] in self?.vaultSheet = nil }
        vaultSheet = sheet
        sheet.showWindow(nil)
    }

    @objc private func openVaultSettings() {
        openSettings()
        settingsWindow?.selectVaultSection()
    }

    // MARK: - LAN sharing

    private func shareMenuItem() -> NSMenuItem {
        let service = ShareService.shared
        let parent = NSMenuItem(title: "文件共享", action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let statusText: String
        if service.isRunning, let address = service.displayAddress {
            statusText = "\(address) · 访问码 \(service.accessCode)"
        } else if service.store.isEnabled {
            statusText = service.lastError ?? "已启用，服务未启动"
        } else {
            statusText = "未启用"
        }
        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        submenu.addItem(status)

        let toggle = NSMenuItem(title: service.store.isEnabled ? "停止共享" : "启用共享",
                                action: #selector(toggleShareService), keyEquivalent: "")
        toggle.target = self
        submenu.addItem(toggle)

        let settings = NSMenuItem(title: "共享设置…",
                                  action: #selector(openShareSettings), keyEquivalent: "")
        settings.target = self
        submenu.addItem(settings)

        if service.isRunning {
            let copy = NSMenuItem(title: "复制访问链接",
                                  action: #selector(copyShareLink), keyEquivalent: "")
            copy.target = self
            submenu.addItem(copy)
        }
        parent.submenu = submenu
        return parent
    }

    @objc private func shareServiceChanged() {
        rebuildStatusMenu()
    }

    @objc private func toggleShareService() {
        let service = ShareService.shared
        Task { @MainActor in
            await service.setEnabled(!service.store.isEnabled)
            self.rebuildStatusMenu()
        }
    }

    @objc private func openShareSettings() {
        openSettings()
        settingsWindow?.selectShareSection()
    }

    @objc private func copyShareLink() {
        guard let link = ShareService.shared.accessLink else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
    }

    private func presentVaultUnlock(_ vault: Vault) {
        vaultSheet = nil
        let sheet = VaultUnlockSheet(vault: vault, manager: vaultManager)
        sheet.onClose = { [weak self] in self?.vaultSheet = nil }
        vaultSheet = sheet
        sheet.showWindow(nil)
    }

    @objc private func openAccessibilityGuide() {
        AccessibilityGuideWindowController.shared.showIfNeeded(force: true)
    }

    @objc private func openScreenCaptureGuide() {
        ScreenCaptureGuideWindowController.shared.showIfNeeded(force: true)
    }

    @objc private func openAutomationGuide() {
        AutomationGuideWindowController.shared.showIfNeeded(force: true)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// Mainstream permission flow: native system prompt first, guide window on top.
    private func requestAccessibilityIfNeeded() {
        // Primary: AXIsProcessTrustedWithOptions prompt (system dialog with a
        // direct "Open System Settings" button). Supplementary: our Chinese guide.
        if !AccessibilityPermission.requestTrust() {
            AccessibilityGuideWindowController.shared.showIfNeeded(force: true)
        }
    }

    /// AI provider entry: flat when there is nothing to choose from (no
    /// provider, or exactly one), a submenu titled with the active provider
    /// once picking actually matters.
    private func aiProviderMenuItem() -> NSMenuItem {
        let providers = settingsStore.providers
        guard let first = providers.first else {
            let item = NSMenuItem(title: "尚未配置 AI 服务", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        if providers.count == 1 {
            return providerMenuItem(first)
        }
        let active = settingsStore.activeProvider
        let parent = NSMenuItem(title: active.map { "AI 服务  \($0.name)" } ?? "AI 服务",
                                action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for provider in providers {
            submenu.addItem(providerMenuItem(provider))
        }
        parent.submenu = submenu
        return parent
    }

    private func providerMenuItem(_ provider: ProviderConfig) -> NSMenuItem {
        let item = NSMenuItem(title: provider.name, action: #selector(selectProvider(_:)),
                              keyEquivalent: "")
        item.target = self
        item.representedObject = provider.id
        item.state = provider.id == settingsStore.activeProviderId ? .on : .off
        return item
    }

    // MARK: - Window tiling

    /// 「更多工具」submenu: low-frequency tools stay one hop away so the
    /// top-level menu does not grow a row per future tool.
    private func moreToolsMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "更多工具", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let entries: [(String, Hotkey, Selector)] = [
            ("二维码", settingsStore.qrCodeHotkey, #selector(openQRWindow)),
            ("下载器", settingsStore.downloaderHotkey, #selector(openDownloaderWindow)),
            ("清理", settingsStore.cleanerHotkey, #selector(openCleanerWindow)),
            ("开发工具", settingsStore.devToolHotkey, #selector(openDevToolWindow)),
            ("API 请求", settingsStore.apiClientHotkey, #selector(openAPIWindow)),
            ("笔记", settingsStore.notesHotkey, #selector(openNoteWindow)),
            ("快捷短语", settingsStore.snippetsHotkey, #selector(openSnippetPanel)),
            ("PDF 工具", settingsStore.pdfToolHotkey, #selector(openPDFToolWindow)),
            ("图片批处理", settingsStore.imageBatchHotkey, #selector(openImageBatchWindow)),
        ]
        for (title, hotkey, action) in entries {
            submenu.addItem(withTitle: "\(title)  \(hotkey.displayText)",
                            action: action, keyEquivalent: "").target = self
        }
        parent.submenu = submenu
        return parent
    }

    /// 「窗口」submenu: every tiling action is reachable by click (the menu is
    /// the discoverable half of the shortcut pair), with its live binding.
    private func windowMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let groups: [[WindowAction]] = [
            [.leftHalf, .rightHalf, .maximize, .center, .nextDisplay],
            [.leftThird, .leftTwoThirds, .rightTwoThirds, .rightThird],
            [.topLeft, .topRight, .bottomLeft, .bottomRight],
            [.toggleOnTop, .restorePrevious],
        ]
        for (groupIndex, actions) in groups.enumerated() {
            if groupIndex > 0 { submenu.addItem(.separator()) }
            for action in actions {
                let hotkeyText = settingsStore.hotkeyForWindowAction(action)
                    .map { "  \($0.displayText)" } ?? ""
                let item = NSMenuItem(title: "\(action.title)\(hotkeyText)",
                                      action: #selector(windowActionClicked(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = action.rawValue
                item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: "rectangle.inset.filled",
                               accessibilityDescription: nil)
                submenu.addItem(item)
            }
        }
        submenu.addItem(.separator())
        let hint = NSMenuItem(title: "作用于当前最前窗口 · 需要辅助功能权限",
                              action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)
        parent.submenu = submenu
        return parent
    }

    // MARK: - Settings import & update checks

    @objc private func settingsImported(_ notification: Notification) {
        settingsStore.reloadFromDefaults()
        // An imported config must NOT silently arm the watchdog: the file can carry
        // SSIDs and portal credentials this machine has never proven, and an armed
        // watchdog joins networks and force-kills the VPN by itself. Everything else is
        // restored as imported; 网络守护 stays off until the user turns it on here.
        var importedNetWatch = settingsStore.netWatchConfig
        let wantedArmed = importedNetWatch.enabled
        importedNetWatch.enabled = false
        netWatch.updateConfig(importedNetWatch)
        if wantedArmed {
            DiagnosticLog.note("settings import: 网络守护 kept OFF — re-enable it in 设置 → 网络守护")
            CaptureToast.shared.show("配置已导入。网络守护不会自动开启，请在「设置 → 网络守护」手动启用。",
                                     symbol: "exclamationmark.triangle", duration: 6)
        }
        inputSourceKeeper.reloadFromPreferences()
        ShareService.shared.reloadFromDefaults()
        SnippetStore.shared.reloadFromDefaults()
        vaultManager.vaultsDidChange()
        SystemMonitor.shared.reload()
        configureStatusIcon()
        rebuildStatusMenu()
        reregisterHotkeys()
        settingsWindow?.reloadAfterImport()
        DiagnosticLog.note("settings backup imported")
    }

    @objc private func systemMonitorChanged(_ notification: Notification) {
        SystemMonitor.shared.reload()
    }

    @objc private func openUpdateRelease(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func updateStateChanged(_ notification: Notification) {
        rebuildStatusMenu()
    }

    @objc private func windowActionClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let action = WindowAction(rawValue: raw) else { return }
        performWindowAction(action)
    }

    private func performWindowAction(_ action: WindowAction) {
        guard AccessibilityPermission.isGranted else {
            requestAccessibilityIfNeeded()
            return
        }
        // A refusal is worth saying out loud: the usual causes are a full-screen
        // app or a window that does not accept AX resizing.
        if !WindowManager.perform(action) {
            let message: String
            switch action {
            case .toggleOnTop:
                message = "无法置顶当前窗口（系统可能不支持该窗口）"
            case .restorePrevious:
                message = "没有可恢复的窗口位置"
            default:
                message = "无法调整当前窗口（全屏应用或不支持窗口调整）"
            }
            CaptureToast.shared.show(message, symbol: action == .toggleOnTop
                                     ? "arrow.up.to.line" : "rectangle.slash")
        }
    }

    // MARK: - Keep awake

    /// Keep-awake state changed (or the minute tick fired): the menu section
    /// and the status icon both reflect the current state.
    private func refreshKeepAwakeUI() {
        configureStatusIcon()
        rebuildStatusMenu()
    }

    /// 「防休眠」submenu: indefinite toggle, three timed presets (checkmark on
    /// the running mode), and an explicit stop entry. The parent title counts
    /// down while a timed session is active.
    private func keepAwakeMenuItem() -> NSMenuItem {
        let title: String
        if keepAwake.isActive {
            if keepAwake.sessionDuration == nil {
                title = "防休眠 · 已开启"
            } else if let minutes = keepAwake.remainingMinutes {
                title = "防休眠 · 剩余 \(minutes) 分钟"
            } else {
                title = "防休眠 · 已开启"
            }
        } else {
            title = "防休眠"
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        // Display policy first: it decides whether the screen stays lit, which
        // matters for a LOCKED session (a lit screen defeats the lock).
        let displayItem = NSMenuItem(title: "允许息屏（锁屏时建议开启）",
                                     action: #selector(toggleKeepAwakeDisplay),
                                     keyEquivalent: "")
        displayItem.target = self
        displayItem.state = settingsStore.keepAwakeAllowsDisplaySleep ? .on : .off
        submenu.addItem(displayItem)
        submenu.addItem(.separator())

        let presets: [(String, TimeInterval?)] = [
            ("开启（直到手动关闭）", nil),
            ("30 分钟", 30 * 60),
            ("1 小时", 60 * 60),
            ("2 小时", 2 * 60 * 60),
        ]
        for (presetTitle, seconds) in presets {
            let item = NSMenuItem(title: presetTitle, action: #selector(startKeepAwake(_:)),
                                  keyEquivalent: "")
            item.target = self
            // nil representedObject = the indefinite preset.
            if let seconds {
                item.representedObject = seconds
            }
            item.state = (keepAwake.isActive && keepAwake.sessionDuration == seconds) ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let stop = NSMenuItem(title: "关闭防休眠", action: #selector(stopKeepAwake),
                              keyEquivalent: "")
        stop.target = self
        stop.isEnabled = keepAwake.isActive
        submenu.addItem(stop)
        submenu.addItem(.separator())
        // caffeinate is a power assertion, not a lid sensor: closing the lid
        // still sleeps. Say so, so "防休眠" is not mistaken for "合盖不睡".
        let lidHint = NSMenuItem(title: "合盖仍会休眠（系统行为）", action: nil, keyEquivalent: "")
        lidHint.isEnabled = false
        submenu.addItem(lidHint)
        parent.submenu = submenu
        return parent
    }

    /// Toggles "let the display sleep" and applies it to the running session
    /// immediately WITHOUT restarting its countdown. A failure to re-launch
    /// caffeinate must not be silent (feedback rule).
    @objc private func toggleKeepAwakeDisplay() {
        let newValue = !settingsStore.keepAwakeAllowsDisplaySleep
        do {
            try keepAwake.setDisplayPolicy(keepDisplayOn: !newValue)
            // Only persist once the change actually took effect; a failed
            // relaunch must not leave a setting that the running session ignores.
            settingsStore.keepAwakeAllowsDisplaySleep = newValue
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法修改息屏设置"
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.runModal()
        }
        rebuildStatusMenu()
    }

    /// Menu action: (re)starts keep-awake with the chosen preset. A start
    /// failure must never be silent (feedback rule) — it surfaces as an alert.
    @objc private func startKeepAwake(_ sender: NSMenuItem) {
        let duration = sender.representedObject as? TimeInterval
        do {
            try keepAwake.enable(for: duration,
                                 keepDisplayOn: !settingsStore.keepAwakeAllowsDisplaySleep)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法开启防休眠"
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func stopKeepAwake() {
        keepAwake.disable()
    }

    // MARK: - Network watchdog

    /// 「网络守护」submenu: enable toggle, live phase, manual check / switch and
    /// a shortcut to the settings page. Every action is also reachable by click
    /// so the watchdog is usable without remembering a hotkey.
    private func netWatchMenuItem() -> NSMenuItem {
        let config = netWatch.config
        let title = config.enabled ? "网络守护 · \(netWatch.phase.title)" : "网络守护"
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let toggle = NSMenuItem(title: "启用网络守护", action: #selector(toggleNetWatch(_:)), keyEquivalent: "")
        toggle.target = self
        toggle.state = config.enabled ? .on : .off
        submenu.addItem(toggle)

        submenu.addItem(.separator())

        let check = NSMenuItem(title: "立即检查", action: #selector(checkNetWatch), keyEquivalent: "")
        check.target = self
        check.isEnabled = config.enabled
        submenu.addItem(check)

        let switchNow = NSMenuItem(title: "立即切换备用网络", action: #selector(switchNetWatchNow), keyEquivalent: "")
        switchNow.target = self
        switchNow.isEnabled = config.enabled
        submenu.addItem(switchNow)

        if config.hasGuardWiFi {
            if netWatch.isGuardChecking {
                let item = NSMenuItem(title: "正在尝试切回坚守 Wi-Fi…", action: nil, keyEquivalent: "")
                item.isEnabled = false
                submenu.addItem(item)
            } else if let next = netWatch.guardNextCheckAt {
                let formatter = DateFormatter()
                formatter.dateFormat = "MM-dd HH:mm:ss"
                let item = NSMenuItem(title: "下次切回坚守 Wi-Fi：\(formatter.string(from: next))",
                                      action: nil, keyEquivalent: "")
                item.isEnabled = false
                submenu.addItem(item)
            }
        }

        submenu.addItem(.separator())

        let settings = NSMenuItem(title: "网络守护设置…", action: #selector(openNetWatchSettings), keyEquivalent: "")
        settings.target = self
        submenu.addItem(settings)

        parent.submenu = submenu
        return parent
    }

    @objc private func toggleNetWatch(_ sender: NSMenuItem) {
        var config = netWatch.config
        config.enabled.toggle()
        netWatch.updateConfig(config)
        rebuildStatusMenu()
    }

    @objc private func checkNetWatch() {
        netWatch.checkNow()
    }

    @objc private func switchNetWatchNow() {
        netWatch.switchNow()
    }

    @objc private func openNetWatchSettings() {
        openSettings()
        settingsWindow?.selectNetWatchSection()
    }

    // MARK: - Input source keeper

    /// 「输入法」submenu: enable toggle, target picker, correction mode, live
    /// status and a shortcut to the system keyboard pane. The keeper stays
    /// inert when the target input source is not installed — the submenu says
    /// so instead of offering a toggle that would do nothing.
    private func inputSourceMenuItem() -> NSMenuItem {
        let keeper = inputSourceKeeper
        let title: String
        if keeper.isEnabled, keeper.status.isReady {
            title = "输入法 · 保持\(keeper.targetDisplayName)"
        } else {
            title = "输入法"
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let toggle = NSMenuItem(title: "保持输入法", action: #selector(toggleInputSourceKeeper(_:)),
                                keyEquivalent: "")
        toggle.target = self
        toggle.state = keeper.isEnabled ? .on : .off
        // An enabled keeper stays toggleable so it can always be turned off,
        // even after the target IME has been uninstalled.
        toggle.isEnabled = keeper.status.isReady || keeper.isEnabled
        submenu.addItem(toggle)

        submenu.addItem(.separator())
        let targetItem = NSMenuItem(title: "目标输入法", action: nil, keyEquivalent: "")
        targetItem.submenu = inputSourceTargetSubmenu()
        submenu.addItem(targetItem)

        submenu.addItem(.separator())
        for mode in InputSourceKeeperMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(setInputSourceKeeperMode(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = keeper.mode == mode ? .on : .off
            item.isEnabled = keeper.status.isReady
            submenu.addItem(item)
        }

        submenu.addItem(.separator())
        let status = NSMenuItem(title: keeper.status.summary, action: nil, keyEquivalent: "")
        status.isEnabled = false
        submenu.addItem(status)
        if let current = keeper.currentSourceName {
            let currentItem = NSMenuItem(title: "当前：\(current)", action: nil, keyEquivalent: "")
            currentItem.isEnabled = false
            submenu.addItem(currentItem)
        }
        if !keeper.status.isReady {
            let open = NSMenuItem(title: "打开输入法设置…", action: #selector(openKeyboardSettings),
                                  keyEquivalent: "")
            open.target = self
            submenu.addItem(open)
        }

        parent.submenu = submenu
        return parent
    }

    /// Radio list of every enabled, selectable **input method** plus an "auto"
    /// entry that falls back to Sogou. Keyboard layouts are excluded so the
    /// user cannot accidentally pin ABC.
    private func inputSourceTargetSubmenu() -> NSMenu {
        let keeper = inputSourceKeeper
        let menu = NSMenu()

        let auto = NSMenuItem(title: "自动（搜狗）", action: #selector(setInputSourceKeeperTarget(_:)),
                              keyEquivalent: "")
        auto.target = self
        auto.representedObject = ""
        auto.state = keeper.targetID == nil ? .on : .off
        menu.addItem(auto)

        let sources = InputSourceKeeper.selectableInputMethods()
        if !sources.isEmpty {
            menu.addItem(.separator())
        }
        // The stored target can be a parent id while the list holds its modes
        // (or vice versa) — exact match first, then a SINGLE prefix-related
        // entry. Without this no radio was lit after picking a source whose
        // id is not stored verbatim.
        let selectedID: String? = {
            guard let target = keeper.targetID else { return nil }
            if sources.contains(where: { $0.id == target }) { return target }
            let matches = sources.filter { InputSourceKeeper.isSameSource($0.id, target) }
            return matches.count == 1 ? matches[0].id : nil
        }()
        for source in sources {
            let item = NSMenuItem(title: source.name, action: #selector(setInputSourceKeeperTarget(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = source.id
            item.state = selectedID == source.id ? .on : .off
            menu.addItem(item)
        }
        // Keep a stored target visible when it is not in the IME list: either a
        // keyboard layout picked before the list was filtered, or an IME that is
        // currently uninstalled/disabled.
        if let target = keeper.targetID,
           !sources.contains(where: { InputSourceKeeper.isSameSource($0.id, target) }) {
            let stillValid = InputSourceKeeper.selectableSources()
                .contains { InputSourceKeeper.isSameSource($0.id, target) }
            menu.addItem(.separator())
            let item = NSMenuItem(title: stillValid ? "\(target)（键盘布局）" : "\(target)（不可用）",
                                  action: #selector(setInputSourceKeeperTarget(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = target
            item.state = .on
            menu.addItem(item)
        }
        return menu
    }

    @objc private func toggleInputSourceKeeper(_ sender: NSMenuItem) {
        let enabled = !inputSourceKeeper.isEnabled
        settingsStore.inputSourceKeeperEnabled = enabled
        inputSourceKeeper.setEnabled(enabled)
        rebuildStatusMenu()
    }

    @objc private func setInputSourceKeeperTarget(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String ?? ""
        let id: String? = raw.isEmpty ? nil : raw
        settingsStore.inputSourceKeeperTarget = id
        inputSourceKeeper.setTarget(id)
        rebuildStatusMenu()
    }

    @objc private func setInputSourceKeeperMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = InputSourceKeeperMode(rawValue: raw) else { return }
        settingsStore.inputSourceKeeperMode = mode
        inputSourceKeeper.setMode(mode)
        rebuildStatusMenu()
    }

    @objc private func openKeyboardSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.keyboard",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    // MARK: - Clipboard history

    /// Clipboard hotkey: toggles, so pressing it twice dismisses the panel.
    private func toggleClipboardHistory() {
        if let panel = clipboardPanel, panel.isVisible {
            panel.dismiss()
        } else {
            clipboardHistoryPanelIfNeeded().present(entries: ClipboardHistoryService.shared.entries)
        }
    }

    @objc private func openClipboardHistory() {
        clipboardHistoryPanelIfNeeded().present(entries: ClipboardHistoryService.shared.entries)
    }

    private func pastePlainTextFromClipboard() {
        if !ClipboardHistoryService.shared.pasteCurrentClipboardAsPlainText() {
            CaptureToast.shared.show("当前剪贴板里没有可粘贴的文本", symbol: "doc.plaintext")
        }
    }

    @objc private func pastePlainTextFromMenu() {
        pastePlainTextFromClipboard()
    }

    private func clipboardHistoryPanelIfNeeded() -> ClipboardHistoryPanelController {
        if let clipboardPanel { return clipboardPanel }
        let controller = ClipboardHistoryPanelController()
        clipboardPanel = controller
        return controller
    }

    // MARK: - Dev tool window (utils-8)

    /// ⌥J toggles the developer tool window (JSON / Base64 / URI).
    /// Close ONLY when the window is actually the focused one — if it is
    /// visible but buried behind other apps' windows, the hotkey must RAISE
    /// it (activate + present), not silently close it.
    private func toggleDevToolWindow() {
        if let devToolWindow, devToolWindow.window?.isVisible == true,
           NSApp.isActive, devToolWindow.window?.isKeyWindow == true {
            devToolWindow.closeAndRelease()
        } else {
            devToolWindowIfNeeded().present()
        }
    }

    @objc private func openDevToolWindow() {
        devToolWindowIfNeeded().present()
    }

    // MARK: - Notes / snippets / PDF / image batch / voice input

    /// ⌥N: a focused note window closes, anything else raises (or opens) it — and an
    /// opening ⌥N lands in a FRESH note, because instant capture is the whole reason
    /// the hotkey exists.
    private func toggleNoteWindow() {
        let window = noteWindowIfNeeded()
        if window.isOnScreen, NSApp.isActive, window.window?.isKeyWindow == true {
            window.closeAndRelease()
        } else {
            window.present(startingNew: true)
        }
    }

    /// Menu entry: read the list, do not steal the editor with an empty note.
    @objc private func openNoteWindow() {
        noteWindowIfNeeded().present(startingNew: false)
    }

    private func noteWindowIfNeeded() -> NoteWindowController {
        if let noteWindow { return noteWindow }
        let window = NoteWindowController()
        noteWindow = window
        return window
    }

    /// ⌥⇧X: same pair rule as the notes panel.
    private func toggleSnippetPanel() {
        let panel = snippetPanelIfNeeded()
        if panel.isVisible, NSApp.isActive, panel.window?.isKeyWindow == true {
            panel.dismiss()
        } else {
            panel.present()
        }
    }

    @objc private func openSnippetPanel() {
        snippetPanelIfNeeded().present()
    }

    private func snippetPanelIfNeeded() -> SnippetPanelController {
        if let snippetPanel { return snippetPanel }
        let panel = SnippetPanelController()
        snippetPanel = panel
        return panel
    }

    /// ⌥F toggles the PDF toolbox (mirrors the dev-tool pair rule: only a focused
    /// window closes, a buried one is raised).
    private func togglePDFToolWindow() {
        if let pdfToolWindow, pdfToolWindow.window?.isVisible == true,
           NSApp.isActive, pdfToolWindow.window?.isKeyWindow == true {
            pdfToolWindow.closeAndRelease()
        } else {
            pdfToolWindowIfNeeded().present()
        }
    }

    @objc private func openPDFToolWindow() {
        pdfToolWindowIfNeeded().present()
    }

    private func pdfToolWindowIfNeeded() -> PDFToolWindowController {
        if let pdfToolWindow { return pdfToolWindow }
        let controller = PDFToolWindowController()
        controller.onClosed = { [weak self] in
            self?.pdfToolWindow = nil
        }
        pdfToolWindow = controller
        return controller
    }

    /// ⌥I toggles the batch image processor.
    private func toggleImageBatchWindow() {
        if let imageBatchWindow, imageBatchWindow.window?.isVisible == true,
           NSApp.isActive, imageBatchWindow.window?.isKeyWindow == true {
            imageBatchWindow.closeAndRelease()
        } else {
            imageBatchWindowIfNeeded().present()
        }
    }

    @objc private func openImageBatchWindow() {
        imageBatchWindowIfNeeded().present()
    }

    private func imageBatchWindowIfNeeded() -> ImageBatchWindowController {
        if let imageBatchWindow { return imageBatchWindow }
        let controller = ImageBatchWindowController()
        controller.onClosed = { [weak self] in
            self?.imageBatchWindow = nil
        }
        imageBatchWindow = controller
        return controller
    }

    /// ⌥⇧T: dictate into the ⌥D window and translate hands-free (press again to
    /// stop early). The window owns the microphone session — see
    /// `TranslationWindowController.startVoiceInput`.
    @objc private func toggleVoiceInput() {
        if translationWindow == nil {
            translationWindow = makeTranslationWindow()
        }
        guard let translationWindow else { return }
        // Hands-free by design: the transcript translates itself when it lands.
        translationWindow.startVoiceInput(autoTranslate: true)
    }

    // MARK: - Window capture

    /// ⌘⇧1: photograph the window under the pointer and keep the shot (copy +
    /// save). ScreenCaptureKit's per-window filter is used instead of cropping
    /// the frozen desktop, so an overlapping window never enters the image.
    @objc private func captureWindowUnderPointer() {
        guard ScreenCapturePermission.isGranted else {
            ScreenCapturePermission.request()
            ScreenCaptureGuideWindowController.shared.showIfNeeded(force: true)
            return
        }
        let point = NSEvent.mouseLocation
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? point.y
        guard let target = WindowHitTester.window(
            at: point, in: WindowHitTester.snapshot(primaryMaxY: primaryMaxY)) else {
            CaptureToast.shared.show("指针下没有可截图的窗口 — 移到窗口内再试",
                                     symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        let windowID = target.windowID
        let pointSize = target.rect.size
        let label = [target.ownerName, target.title]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        CaptureToast.shared.show("正在截取窗口…", symbol: "macwindow", duration: 20)
        Task { @MainActor in
            do {
                let image = try await Task.detached(priority: .userInitiated) {
                    try await ScreenCaptureService.captureWindow(id: windowID)
                }.value
                CaptureToast.shared.hide()
                CaptureExporter.copyToPasteboard(image, pointSize: pointSize)
                saveCapturedImage(image, alsoCopied: true)
                if !label.isEmpty {
                    CaptureToast.shared.show("已截取窗口 \(label)", symbol: "macwindow", duration: 2)
                }
            } catch {
                CaptureToast.shared.hide()
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "窗口截图失败"
                alert.informativeText = Self.windowCaptureMessage(for: error)
                alert.runModal()
            }
        }
    }

    private static func windowCaptureMessage(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Developer tool window

    private func devToolWindowIfNeeded() -> DevToolWindowController {
        if let devToolWindow { return devToolWindow }
        let controller = DevToolWindowController()
        // A formatted JSON tree can be heavy — closing the window drops the
        // whole controller (window + texts + nodes) so nothing lingers.
        controller.onClosed = { [weak self] in
            self?.devToolWindow = nil
        }
        devToolWindow = controller
        return controller
    }

    // MARK: - API request window

    /// ⌥A toggles the Postman-style API request window: only a focused window
    /// closes; a visible-but-buried one is raised.
    private func toggleAPIWindow() {
        if let apiWindow, apiWindow.window?.isVisible == true,
           NSApp.isActive, apiWindow.window?.isKeyWindow == true {
            apiWindow.closeAndRelease()
        } else {
            apiWindowIfNeeded().present()
        }
    }

    @objc private func openAPIWindow() {
        apiWindowIfNeeded().present()
    }

    private func apiWindowIfNeeded() -> APIWindowController {
        if let apiWindow { return apiWindow }
        let controller = APIWindowController()
        controller.onClosed = { [weak self] in
            self?.apiWindow = nil
        }
        apiWindow = controller
        return controller
    }

    // MARK: - Downloader window

    /// ⌥⇧D toggles like the cleaner: a visible-but-buried window is raised,
    /// only a focused one closes.
    private func toggleDownloaderWindow() {
        if let downloadWindow, downloadWindow.window?.isVisible == true,
           NSApp.isActive, downloadWindow.window?.isKeyWindow == true {
            downloadWindow.window?.performClose(nil)
        } else {
            downloaderWindowIfNeeded().present()
        }
    }

    @objc private func openDownloaderWindow() {
        downloaderWindowIfNeeded().present()
    }

    private func downloaderWindowIfNeeded() -> DownloadWindowController {
        if let downloadWindow { return downloadWindow }
        let controller = DownloadWindowController()
        // The window is only a view over DownloadManager — closing it must not
        // stop transfers, so the controller is dropped but the manager lives on.
        controller.onClosed = { [weak self] in
            self?.downloadWindow = nil
        }
        downloadWindow = controller
        return controller
    }

    // MARK: - Cleaner window (cleaner)

    /// ⌥C toggles the cleaner window. Same raise-vs-close rule as the dev
    /// tool: a visible but buried window is RAISED, only a focused one closes.
    private func toggleCleanerWindow() {
        if let cleanerWindow, cleanerWindow.window?.isVisible == true,
           NSApp.isActive, cleanerWindow.window?.isKeyWindow == true {
            cleanerWindow.closeAndRelease()
        } else {
            cleanerWindowIfNeeded().present()
        }
    }

    @objc private func openCleanerWindow() {
        cleanerWindowIfNeeded().present()
    }

    private func cleanerWindowIfNeeded() -> CleanerWindowController {
        if let cleanerWindow { return cleanerWindow }
        let controller = CleanerWindowController()
        // Closing drops every page, scan result and task — a 200k-file scan
        // must never survive a closed window.
        controller.onClosed = { [weak self] in
            self?.cleanerWindow = nil
        }
        cleanerWindow = controller
        return controller
    }


    // MARK: - QR window (utils-6)

    /// ⌥Q toggles the dedicated QR window (generate / decode).
    private func toggleQRWindow() {
        if let qrWindow, qrWindow.window?.isVisible == true {
            qrWindow.window?.orderOut(nil)
        } else {
            qrWindowIfNeeded().present()
        }
    }

    @objc private func openQRWindow() {
        qrWindowIfNeeded().present()
    }

    private func qrWindowIfNeeded() -> QRWindowController {
        if let qrWindow { return qrWindow }
        let controller = QRWindowController()
        qrWindow = controller
        return controller
    }

    // MARK: - Screen color picker

    /// Status-menu entry for the picker (the hotkey is not the only way in).
    @objc private func openColorPicker() {
        runColorPickerFlow()
    }

    /// ⌥P flow: the loupe samples pixels via CGDisplayCreateImage, which needs
    /// the same Screen Recording grant as the screenshot flow.
    private func runColorPickerFlow() {
        guard ScreenCapturePermission.isGranted else {
            ScreenCapturePermission.request()
            ScreenCaptureGuideWindowController.shared.showIfNeeded(force: true)
            return
        }
        EyedropperController.shared.begin()
    }

    // MARK: - Selection action bar (explicit invocation)

    /// ⌥S flow: the user asked for the chips, so this runs the FULL capture
    /// chain (AX + synthetic-⌘C fallback) at the pointer and shows the bar —
    /// the escape hatch when the automatic bar is switched off, and the only
    /// way to reach it in apps that expose no AX selected text.
    /// With 「快捷键直接翻译」 on, the same capture runs the built-in 翻译
    /// action straight away — no bar, no second click.
    private func runSelectionBarFlow() {
        guard AccessibilityPermission.isGranted else {
            requestAccessibilityIfNeeded()
            return
        }
        if settingsStore.selectionBarDirectTranslate {
            runDirectTranslateFlow()
            return
        }
        SelectionActionBarController.shared.showForCurrentSelection(at: NSEvent.mouseLocation)
    }

    /// ⌥S with 「快捷键直接翻译」: capture the selection and run the built-in
    /// 翻译 action immediately (same pipeline as the 翻译 chip — the result
    /// panel is the only UI). The pasteboard is kept: this is an explicit
    /// user command, exactly like the bar path.
    private func runDirectTranslateFlow() {
        SelectionActionBarController.shared.dismiss()
        guard let action = settingsStore.aiActions.first(where: {
            $0.id == QuickActionCatalog.translateActionID
        }) else { return }
        textCapture.captureSelectedText(clipboardPolicy: .keep) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let text):
                lastCapturedSourceText = text
                runQuickAction(action)
            case .failure(let error):
                CaptureToast.shared.show(error.localizedDescription, symbol: "text.cursor")
            }
        }
    }

    // MARK: - Pipeline

    /// ⌥+E flow: capture → floating result panel (unchanged behavior).
    private func runPipeline(mode: TranslateMode) {
        // Latest-wins: cancel any in-flight request before starting a new capture.
        inFlightTask?.cancel()
        inFlightTask = nil

        guard AccessibilityPermission.isGranted else {
            // Missing permission → native prompt + guide, NOT just a panel error.
            requestAccessibilityIfNeeded()
            return
        }
        guard let provider = settingsStore.activeProvider else {
            resultPanel?.showError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        guard let panel = resultPanel else { return }
        // The floating selection bar must not hover over the result panel.
        SelectionActionBarController.shared.dismiss()
        // Fresh action chips on every show, so Settings edits apply live
        // (the persisted list includes the seeded built-ins).
        panel.quickActions = settingsStore.aiActions
        panel.showLoading(near: mouseLocation, mode: mode) { [weak self] in
            self?.inFlightTask?.cancel()
        }

        inFlightTask = Task { [aiClient, textCapture, panel] in
            let captured: Result<String, CaptureError> = await withCheckedContinuation { continuation in
                textCapture.captureSelectedText { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }

            switch captured {
            case .failure(let error):
                panel.showError(error.localizedDescription)
                return
            case .success(let text):
                lastCapturedSourceText = text
                // The panel's speaker reads the captured source and shows its
                // IPA when it is a single English word.
                panel.sourceText = text
                let task = LanguageRouter.makeTask(text: text)
                let systemPrompt = PromptBuilder.systemPrompt(mode: mode, language: task.language)
                let userPrompt = PromptBuilder.userPrompt(text: text, mode: mode)
                do {
                    guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                        panel.showError("该服务未配置 API Key，请在设置中填写")
                        return
                    }
                // Streamed: the panel fills in as the model writes, so a long
                // selection no longer sits behind an unchanging spinner.
                var reply = try await aiClient.stream(provider: provider, apiKey: apiKey,
                                                      systemPrompt: systemPrompt,
                                                      userPrompt: userPrompt,
                                                      jsonMode: true) { preview in
                    guard !Task.isCancelled else { return }
                    panel.showStreamPreview(preview)
                }
                guard !Task.isCancelled else { return }
                // Reasoning models occasionally emit a literal "{}" (the answer
                // lands only in thinking) — one retry beats a failed ⌥E.
                if PromptBuilder.parse(reply) == nil {
                    DiagnosticLog.note("pipeline parse failed — retrying once")
                    reply = try await aiClient.complete(provider: provider, apiKey: apiKey,
                                                        systemPrompt: systemPrompt,
                                                        userPrompt: userPrompt)
                    guard !Task.isCancelled else { return }
                }
                guard let result = PromptBuilder.parse(reply) else {
                    panel.showError("AI 返回异常（未包含有效结果，可能被截断），请重试")
                    return
                }
                beginFollowUpContext(source: text,
                                     result: Self.followUpResultContext(source: text, result: result))
                panel.showResult(result, replaceEnabled: AccessibilityPermission.isGranted)
                let stored = result.translation.isEmpty ? result.corrected : result.translation
                recordTranslation(input: text, output: stored)
                } catch {
                    guard !Task.isCancelled else { return }
                    let message = Self.errorMessage(for: error)
                    panel.showError(message)
                }
            }
        }
    }

    /// ⌥+D flow (It8): dedicated input window. Show it immediately (without
    /// stealing focus so the synthetic ⌘C still targets the original app),
    /// then pre-fill + translate on capture success, or focus the empty input
    /// for typing when nothing is selected.
    private func runTranslationWindowFlow() {
        inFlightTask?.cancel()
        inFlightTask = nil

        guard AccessibilityPermission.isGranted else {
            requestAccessibilityIfNeeded()
            return
        }

        if translationWindow == nil {
            translationWindow = makeTranslationWindow()
        }
        guard let window = translationWindow else { return }
        window.presentWithoutActivating()

        // Try to capture the current selection while the original app still has focus.
        textCapture.captureSelectedText { result in
            switch result {
            case .success(let text):
                window.prefillAndTranslate(text)
            case .failure:
                // No selection (or capture failed) → empty input, ready for typing.
                window.activateAndFocusInput()
            }
        }
    }

    private func makeTranslationWindow() -> TranslationWindowController {
        let window = TranslationWindowController()
        window.onTranslate = { [weak self] text in
            guard let self else { return }
            self.translateTypedText(text)
        }
        window.onGenerateQR = { [weak self] text in
            self?.generateAndPinQR(text)
        }
        window.onShowHistory = { [weak self] in
            self?.showTranslationHistory()
        }
        window.onTranslated = { [weak self] input, output in
            self?.recordTranslation(input: input, output: output)
        }
        return window
    }

    // MARK: - Translation history

    /// 历史 button in the ⌥D window: a popover with search / favourites.
    /// Picking a record refills the window and copies the stored translation.
    private func showTranslationHistory() {
        if historyPanel == nil {
            let controller = TranslationHistoryPanelController()
            controller.onPick = { [weak self] record in
                self?.translationWindow?.applyHistoryRecord(record)
            }
            historyPanel = controller
        }
        guard let panel = historyPanel else { return }
        if panel.isVisible {
            panel.dismiss()
        } else {
            panel.present()
        }
    }

    /// Every successful translation lands in the local history (input, output,
    /// provider, date). Silent by design — the history panel is the surface.
    private func recordTranslation(input: String, output: String) {
        let provider = settingsStore.activeProvider?.name ?? "未知服务"
        TranslationHistoryStore.shared.add(input: input, output: output, provider: provider)
    }

    /// Translates text entered in the input window and renders below it.
    private func translateTypedText(_ text: String) {
        guard let window = translationWindow else { return }
        guard let provider = settingsStore.activeProvider else {
            window.showError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }
        inFlightTask?.cancel()
        inFlightTask = Task { [aiClient, window] in
            // Single-exit loading reset: every path (result, error, cancellation,
            // missing key) guarantees the spinner/status clear. A SUPERSEDED
            // task must not clear it — the newer translation still runs, and
            // its spinner would vanish.
            defer { if !Task.isCancelled { window.setLoading(false) } }
            let task = LanguageRouter.makeTask(text: text)
            let systemPrompt = PromptBuilder.systemPrompt(mode: .translate, language: task.language)
            let userPrompt = PromptBuilder.userPrompt(text: text, mode: .translate)
            do {
                guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                    window.showError("该服务未配置 API Key，请在设置中填写")
                    return
                }
                // Streamed: the result area fills in as the model writes, which
                // is also what keeps a long paragraph under the timeout.
                let reply = try await aiClient.stream(provider: provider, apiKey: apiKey,
                                                      systemPrompt: systemPrompt,
                                                      userPrompt: userPrompt,
                                                      jsonMode: true) { preview in
                    guard !Task.isCancelled else { return }
                    window.showStreamPreview(preview)
                }
                guard !Task.isCancelled else { return }
                guard let result = PromptBuilder.parse(reply) else {
                    window.showError("AI 返回异常（未包含有效结果，可能被截断），请重试")
                    return
                }
                let text = (result.translation.isEmpty ? result.corrected : result.translation)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // Blank result (e.g. reasoning model truncated into empty fields)
                // must surface an error, never a silently blank result area.
                if text.isEmpty {
                    window.showError("AI 返回为空（可能被截断），请重试或更换模型")
                } else {
                    // The spelling fix is display-only — the translation already
                    // used the repaired text. Pass it only when a real
                    // translation came back; otherwise it IS the result.
                    window.showResult(text, corrected: result.translation.isEmpty ? "" : result.corrected)
                }
            } catch {
                guard !Task.isCancelled else { return }
                window.showError(Self.errorMessage(for: error))
            }
        }
    }

    // MARK: - AI quick actions

    /// System prompt for quick actions: plain-text output, no JSON contract.
    private static let quickActionSystemPrompt = """
    You are a desktop text assistant. Follow the user's instruction exactly and \
    output ONLY the resulting text — no explanations, no markdown fences, no JSON, \
    no thinking.
    """

    /// Runs a quick action (翻译 / 纠正 / 润色 / 改写 / custom) against the
    /// text of the last capture and renders the reply in the same result panel.
    private func runQuickAction(_ action: QuickAction) {
        guard let source = lastCapturedSourceText, !source.isEmpty,
              let panel = resultPanel else { return }
        // Selection-bar path: the bar dismisses itself, but the ⌥E-panel chip
        // path leaves it hanging over the result — close it here too, and
        // refresh the chips so a Settings edit is reflected immediately.
        SelectionActionBarController.shared.dismiss()
        panel.quickActions = settingsStore.aiActions
        panel.sourceText = source
        guard let provider = settingsStore.activeProvider else {
            panel.showError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }

        // The built-in 翻译 runs the EXACT pipeline of the ⌥D translation
        // window (LanguageRouter → PromptBuilder → {"corrected","translation"}
        // parse): identical prompt, JSON contract, reasoning-model recovery and
        // truncation retry. The template pipeline could not match it on long
        // selections (forced JSON mode on a plain-text instruction).
        if action.id == QuickActionCatalog.translateActionID {
            inFlightTask?.cancel()
            panel.showQuickLoading(actionName: action.name)
            DiagnosticLog.note("quick[\(action.name)] start len=\(source.count) provider=\(provider.model)")
            inFlightTask = Task { [aiClient, panel] in
                do {
                    guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                        DiagnosticLog.note("quick[\(action.name)] missing API key")
                        panel.showError("该服务未配置 API Key，请在设置中填写")
                        return
                    }
                    let task = LanguageRouter.makeTask(text: source)
                    let systemPrompt = PromptBuilder.systemPrompt(mode: .translate,
                                                                  language: task.language)
                    let userPrompt = PromptBuilder.userPrompt(text: source, mode: .translate)
                    var reply = try await aiClient.stream(provider: provider, apiKey: apiKey,
                                                          systemPrompt: systemPrompt,
                                                          userPrompt: userPrompt,
                                                          jsonMode: true) { preview in
                        guard !Task.isCancelled else { return }
                        panel.showStreamPreview(preview)
                    }
                    if Task.isCancelled { return }
                    // Reasoning models occasionally emit a literal "{}" (seen in
                    // ai.log: content=2, answer rehearsed only in reasoning) —
                    // one automatic retry beats making the user click again.
                    if PromptBuilder.parse(reply) == nil {
                        DiagnosticLog.note("quick[\(action.name)] parse failed (\(reply.prefix(40))) — retrying once")
                        reply = try await aiClient.complete(provider: provider, apiKey: apiKey,
                                                            systemPrompt: systemPrompt,
                                                            userPrompt: userPrompt)
                    }
                    guard !Task.isCancelled else {
                        DiagnosticLog.note("quick[\(action.name)] cancelled after complete")
                        return
                    }
                    DiagnosticLog.note("quick[\(action.name)] reply \(reply.count) chars: \(reply.prefix(80))")
                    guard let result = PromptBuilder.parse(reply) else {
                        DiagnosticLog.note("quick[\(action.name)] parse failed after retry")
                        panel.showError("AI 返回异常（未包含有效结果，可能被截断），请重试")
                        return
                    }
                    let translated = (result.translation.isEmpty
                                      ? result.corrected : result.translation)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if translated.isEmpty {
                        DiagnosticLog.note("quick[\(action.name)] empty translation")
                        panel.showError("AI 返回为空（可能被截断），请重试或更换模型")
                    } else {
                        DiagnosticLog.note("quick[\(action.name)] showing result \(translated.count) chars")
                        beginFollowUpContext(source: source, result: translated)
                        panel.showQuickResult(title: action.name, text: translated,
                                              replaceEnabled: AccessibilityPermission.isGranted)
                        // The 翻译 chip is a real translation: it belongs in the
                        // history just like the ⌥D window's results.
                        recordTranslation(input: source, output: translated)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    DiagnosticLog.note("quick[\(action.name)] error: \(error.localizedDescription)")
                    panel.showError(Self.errorMessage(for: error))
                }
            }
            return
        }

        // Plain-text actions (纠正 / 润色 / 改写 / custom): NO forced JSON mode —
        // the answer is plain text, and json_object made long replies come back
        // as truncated / multi-key JSON the extractor could not recover.
        inFlightTask?.cancel()
        panel.showQuickLoading(actionName: action.name)
        DiagnosticLog.note("quick[\(action.name)] start len=\(source.count) provider=\(provider.model)")
        inFlightTask = Task { [aiClient, panel] in
            do {
                guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                    DiagnosticLog.note("quick[\(action.name)] missing API key")
                    panel.showError("该服务未配置 API Key，请在设置中填写")
                    return
                }
                let reply = try await aiClient.complete(provider: provider, apiKey: apiKey,
                                                        systemPrompt: Self.quickActionSystemPrompt,
                                                        userPrompt: action.resolvedPrompt(for: source),
                                                        jsonMode: false)
                guard !Task.isCancelled else {
                    DiagnosticLog.note("quick[\(action.name)] cancelled after complete")
                    return
                }
                DiagnosticLog.note("quick[\(action.name)] reply \(reply.count) chars: \(reply.prefix(80))")
                // JSON-wrapped replies from weak models are unwrapped here.
                let cleaned = PromptBuilder.extractPlainText(reply)
                if cleaned.isEmpty {
                    DiagnosticLog.note("quick[\(action.name)] empty after extract")
                    panel.showError("AI 返回为空（可能被截断），请重试或更换模型")
                } else {
                    DiagnosticLog.note("quick[\(action.name)] showing result \(cleaned.count) chars")
                    beginFollowUpContext(source: source, result: cleaned)
                    panel.showQuickResult(title: action.name, text: cleaned,
                                          replaceEnabled: AccessibilityPermission.isGranted)
                }
            } catch {
                guard !Task.isCancelled else { return }
                DiagnosticLog.note("quick[\(action.name)] error: \(error.localizedDescription)")
                panel.showError(Self.errorMessage(for: error))
            }
        }
    }

    // MARK: - Result panel follow-ups

    private static let followUpSystemPrompt = """
    You are a helpful assistant answering follow-up questions about a text and \
    the AI result produced from it. Use the original text and the result below \
    as context. Answer the user's question directly and concisely in the same \
    language as the question. Output plain text only — no explanations, no \
    markdown fences, no JSON.
    """

    /// The grammar pipeline's result as follow-up context, labelled the way
    /// the panel displays it (a "correction" identical to the source is noise).
    private static func followUpResultContext(source: String,
                                              result: GrammarResult) -> String {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = result.corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = result.translation.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !corrected.isEmpty, corrected != trimmedSource {
            parts.append("纠正后：\n\(corrected)")
        }
        if !translation.isEmpty {
            parts.append("翻译：\n\(translation)")
        }
        return parts.joined(separator: "\n\n")
    }

    /// Snapshots a freshly shown result as follow-up context and starts a new
    /// conversation (a still-running follow-up belongs to the prior result).
    private func beginFollowUpContext(source: String, result: String) {
        followUpTask?.cancel()
        followUpTask = nil
        followUpContext = (source, result)
        followUpHistory = []
    }

    private func runFollowUp(_ question: String) {
        guard let panel = resultPanel else { return }
        guard let context = followUpContext else {
            panel.showFollowUpError("当前结果已失效，请重新划词翻译")
            return
        }
        guard let provider = settingsStore.activeProvider else {
            panel.showFollowUpError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }
        guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
            panel.showFollowUpError("该服务未配置 API Key，请在设置中填写")
            return
        }
        var system = Self.followUpSystemPrompt
        let source = context.source.trimmingCharacters(in: .whitespacesAndNewlines)
        if !source.isEmpty {
            system += "\n\nOriginal text:\n\"\"\"\n\(source)\n\"\"\""
        }
        system += "\n\nResult:\n\"\"\"\n\(context.result)\n\"\"\""
        var messages: [AIClient.Message] = [AIClient.Message(role: "system", content: system)]
        messages.append(contentsOf: followUpHistory)
        messages.append(AIClient.Message(role: "user", content: question))
        followUpTask?.cancel()
        DiagnosticLog.note("followup start provider=\(provider.model) q=\(question.prefix(40))")
        followUpTask = Task { [aiClient, panel] in
            do {
                let reply = try await aiClient.stream(provider: provider, apiKey: apiKey,
                                                      messages: messages,
                                                      jsonMode: false) { preview in
                    guard !Task.isCancelled else { return }
                    panel.showFollowUpPreview(preview)
                }
                guard !Task.isCancelled else { return }
                let cleaned = PromptBuilder.extractPlainText(reply)
                guard !cleaned.isEmpty else {
                    DiagnosticLog.note("followup empty reply")
                    panel.showFollowUpError("AI 返回为空（可能被截断），请重试或更换模型")
                    return
                }
                DiagnosticLog.note("followup ✓ \(cleaned.count) chars")
                followUpHistory.append(AIClient.Message(role: "user", content: question))
                followUpHistory.append(AIClient.Message(role: "assistant", content: cleaned))
                panel.showFollowUpAnswer(cleaned)
            } catch {
                guard !Task.isCancelled else { return }
                DiagnosticLog.note("followup error: \(error.localizedDescription)")
                panel.showFollowUpError(Self.errorMessage(for: error))
            }
        }
    }

    // MARK: - QR generation

    /// Generates a QR for `text` and pins it as a floating image (drag to
    /// move; right-click to copy / save — same affordances as pinned shots).
    private func generateAndPinQR(_ text: String) {
        do {
            let image = try QRService.generateQR(for: text)
            let pointSize = CGSize(width: 240, height: 240)
            // Centered on the screen the pointer is on.
            let pointer = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
            let origin = CGPoint(x: visible.midX - pointSize.width / 2,
                                 y: visible.midY - pointSize.height / 2)
            PinWindowController.show(image: image, pointSize: pointSize, at: origin)
            CaptureToast.shared.show("二维码已生成 · 拖动移动，右键可复制 / 保存",
                                     symbol: "qrcode", duration: 2.5)
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "生成二维码失败"
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.runModal()
        }
    }

    /// Result panel's QR chip: code for the last captured selection.
    private func generateQRFromSelection() {
        guard let text = lastCapturedSourceText, !text.isEmpty else { return }
        generateAndPinQR(text)
    }

    /// Uniform Chinese error message for pipeline failures.
    private static func errorMessage(for error: Error) -> String {
        (error as? AIError)?.errorDescription
            ?? (error as? LocalizedError)?.errorDescription
            ?? "请求失败：\(error.localizedDescription)"
    }

    // MARK: - Screenshot

    /// ⌘⇧2 flow: permission gate → freeze screens → selection overlay.
    /// `scrollingArmed` / `recordingArmed` make the committed selection start
    /// that action straight away (menu 「滚动截图」 / 「录屏」).
    private func runCaptureFlow(scrollingArmed: Bool = false, recordingArmed: Bool = false) {
        guard ScreenCapturePermission.isGranted else {
            ScreenCapturePermission.request()
            ScreenCaptureGuideWindowController.shared.showIfNeeded(force: true)
            return
        }
        Task { await captureOverlay.begin(scrollingArmed: scrollingArmed,
                                          recordingArmed: recordingArmed) }
    }

    @objc private func startCapture() {
        runCaptureFlow()
    }

    @objc private func startScrollingCapture() {
        runCaptureFlow(scrollingArmed: true)
    }

    /// Menu / ⌥R: start a recording, or stop the one in progress.
    @objc private func toggleRecording() {
        if captureOverlay.isRecordingActive {
            captureOverlay.stopRecording()
        } else {
            runCaptureFlow(recordingArmed: true)
        }
    }

    /// The overlay already closed; only the disk write is left. `alsoCopied` is
    /// true for the double-click path (the image is already on the pasteboard),
    /// so a single toast can report both outcomes.
    private func saveCapturedImage(_ image: CGImage, alsoCopied: Bool) {
        let directory = settingsStore.captureSaveDirectory
        let format = settingsStore.captureFormat
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) { [image] in
                    try CaptureExporter.save(image, to: directory, format: format)
                }.value
                CaptureToast.shared.show(alsoCopied
                                         ? "已复制并保存 · \(url.lastPathComponent)"
                                         : "已保存 · \(url.lastPathComponent)",
                                         symbol: alsoCopied ? "doc.on.doc"
                                                            : "square.and.arrow.down")
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = alsoCopied ? "已复制，但保存截图失败" : "保存截图失败"
                let reason = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                alert.informativeText = alsoCopied
                    ? "图片已在剪贴板，写入文件时出错：\(reason)"
                    : reason
                alert.runModal()
            }
        }
    }

    // MARK: - Screen recording

    /// The MP4 is already on disk; report it, export the GIF when the HUD asked
    /// for one, and trash the intermediate MP4 for GIF-only exports.
    private func handleRecordingFinished(_ url: URL, mode: RecordingExportMode) {
        if mode == .mp4 {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            CaptureToast.shared.show("录屏已保存 · \(url.lastPathComponent)（\(sizeText)）",
                                     symbol: "record.circle")
            if settingsStore.recordingRevealInFinder {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            return
        }

        let gifURL = url.deletingPathExtension().appendingPathExtension("gif")
        let options = settingsStore.gifOptions
        let reveal = settingsStore.recordingRevealInFinder
        Task { [url, gifURL, mode, options, reveal] in
            do {
                let result = try await GifExporter.export(videoURL: url,
                                                          outputURL: gifURL,
                                                          options: options)
                if mode == .gif {
                    // GIF was the only requested output.
                    try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
                let gifSize = ByteCountFormatter.string(fromByteCount: Int64(result.byteCount),
                                                        countStyle: .file)
                let suffix = result.wasCompressed ? "（已自动压缩）" : ""
                let message: String
                switch mode {
                case .gif:
                    message = "GIF 已导出 · \(gifURL.lastPathComponent)（\(gifSize)\(suffix)）"
                case .both:
                    message = "MP4 与 GIF 已导出 · \(gifURL.lastPathComponent)（\(gifSize)\(suffix)）"
                case .mp4:
                    message = ""
                }
                CaptureToast.shared.show(message, symbol: "photo.on.rectangle")
                if reveal {
                    NSWorkspace.shared.activateFileViewerSelecting(mode == .both ? [url, gifURL] : [gifURL])
                }
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                CaptureToast.shared.show("GIF 导出失败：\(reason)（MP4 已保留）",
                                         symbol: "exclamationmark.triangle", duration: 3.2)
                if reveal {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    // MARK: - Screenshot AI (vision)

    /// 「AI 解释」/「提取表格」 on the capture toolbar: the composited selection
    /// goes to the active provider as a data URL. The result reuses the result
    /// panel (loading → text, auto-copied), so the screenshot tool and the
    /// translate tool share one output surface.
    private func runScreenshotVision(_ image: CGImage, task: ScreenshotVisionTask) {
        guard let provider = settingsStore.activeProvider else {
            resultPanel?.showError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }
        resultPanel?.quickActions = []
        resultPanel?.sourceText = ""
        resultPanel?.showQuickLoading(actionName: task.displayName)
        inFlightTask?.cancel()
        inFlightTask = Task { [aiClient, weak self] in
            do {
                guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                    self?.resultPanel?.showError("该服务未配置 API Key，请在设置中填写")
                    return
                }
                let dataURL = try await Task.detached(priority: .userInitiated) {
                    try VisionImagePreparer.dataURL(for: image)
                }.value
                let reply = try await aiClient.completeVision(provider: provider, apiKey: apiKey,
                                                              systemPrompt: task.systemPrompt,
                                                              userPrompt: task.userPrompt,
                                                              imageDataURL: dataURL)
                guard !Task.isCancelled else { return }
                let cleaned = PromptBuilder.extractPlainText(reply)
                if cleaned.isEmpty {
                    self?.resultPanel?.showError("AI 返回为空，请重试或更换支持视觉的模型")
                } else {
                    self?.beginFollowUpContext(source: "", result: cleaned)
                    self?.resultPanel?.showQuickResult(title: task.displayName, text: cleaned,
                                                       replaceEnabled: false)
                }
            } catch {
                guard !Task.isCancelled else { return }
                DiagnosticLog.note("vision[\(task.displayName)] error: \(error.localizedDescription)")
                self?.resultPanel?.showError(Self.errorMessage(for: error))
            }
        }
    }

    // MARK: - Screenshot OCR → translation

    /// 「翻译文字」 on the capture toolbar: OCR text from the selection runs the
    /// exact same LanguageRouter → PromptBuilder → parse/retry pipeline as the
    /// built-in 翻译 quick action, with the result panel anchored at the
    /// selection centre instead of the mouse.
    private func runScreenshotTranslate(_ text: String, near point: CGPoint) {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, let panel = resultPanel else { return }
        SelectionActionBarController.shared.dismiss()
        lastCapturedSourceText = source
        panel.quickActions = settingsStore.aiActions
        panel.sourceText = source
        guard let provider = settingsStore.activeProvider else {
            panel.showError("尚未选择当前使用的 AI 服务，请在菜单栏图标或设置… 中选择")
            return
        }
        inFlightTask?.cancel()
        panel.showQuickLoading(actionName: "翻译", near: NSPoint(x: point.x, y: point.y))
        DiagnosticLog.note("ocr-translate start len=\(source.count) provider=\(provider.model)")
        inFlightTask = Task { [aiClient, panel] in
            do {
                guard let apiKey = KeychainStore.loadAPIKey(for: provider.id), !apiKey.isEmpty else {
                    panel.showError("该服务未配置 API Key，请在设置中填写")
                    return
                }
                let task = LanguageRouter.makeTask(text: source)
                let systemPrompt = PromptBuilder.systemPrompt(mode: .translate,
                                                              language: task.language)
                let userPrompt = PromptBuilder.userPrompt(text: source, mode: .translate)
                var reply = try await aiClient.stream(provider: provider, apiKey: apiKey,
                                                      systemPrompt: systemPrompt,
                                                      userPrompt: userPrompt,
                                                      jsonMode: true) { preview in
                    guard !Task.isCancelled else { return }
                    panel.showStreamPreview(preview)
                }
                if Task.isCancelled { return }
                if PromptBuilder.parse(reply) == nil {
                    DiagnosticLog.note("ocr-translate parse failed — retrying once")
                    reply = try await aiClient.complete(provider: provider, apiKey: apiKey,
                                                        systemPrompt: systemPrompt,
                                                        userPrompt: userPrompt)
                }
                guard !Task.isCancelled else { return }
                guard let result = PromptBuilder.parse(reply) else {
                    panel.showError("AI 返回异常（未包含有效结果，可能被截断），请重试")
                    return
                }
                let translated = (result.translation.isEmpty
                                  ? result.corrected : result.translation)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !translated.isEmpty else {
                    panel.showError("AI 返回为空（可能被截断），请重试或更换模型")
                    return
                }
                beginFollowUpContext(source: source, result: translated)
                panel.showQuickResult(title: "翻译", text: translated,
                                      replaceEnabled: AccessibilityPermission.isGranted)
                recordTranslation(input: source, output: translated)
            } catch {
                guard !Task.isCancelled else { return }
                DiagnosticLog.note("ocr-translate error: \(error.localizedDescription)")
                panel.showError(Self.errorMessage(for: error))
            }
        }
    }

    // MARK: - Launch items

    /// Launcher hotkey: toggles, so pressing it twice is a no-op instead of
    /// stacking a second panel on top of the first.
    private func toggleLauncher() {
        let window = launcherWindowIfNeeded()
        if window.isVisible {
            window.dismiss()
        } else {
            configureLauncher(window)
            window.present(items: settingsStore.launchItems)
        }
    }

    /// Read at present time, so a settings change applies without a relaunch.
    private func configureLauncher(_ launcher: LauncherWindowController) {
        launcher.fileSearchScope = settingsStore.launcherFileSearchScope
        launcher.fileSearchExcludesDev = settingsStore.launcherFileSearchExcludesDev
    }

    private func launcherWindowIfNeeded() -> LauncherWindowController {
        if let launcherWindow { return launcherWindow }
        let controller = LauncherWindowController()
        controller.onOpenItem = { [weak self] item in self?.perform(item) }
        controller.onOpenApp = { [weak self] url in self?.openApplication(at: url) }
        controller.onOpenFile = { [weak self] url in self?.openFile(at: url) }
        controller.onRevealFile = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        controller.onOpenDirect = { [weak self] raw in self?.openDirect(raw) }
        controller.onOpenSystem = { [weak self] command in self?.performSystemCommand(command) }
        controller.onOpenSettingsPane = { [weak self] pane in self?.openSystemSettingsPane(pane) }
        controller.onRunShortcut = { [weak self] name in self?.runShortcut(named: name) }
        controller.onFindPort = { [weak self] port in self?.inspectPort(port) }
        launcherWindow = controller
        return controller
    }

    @objc private func openLauncherMenu() {
        let window = launcherWindowIfNeeded()
        configureLauncher(window)
        window.present(items: settingsStore.launchItems)
    }

    /// App found by the launcher's index (not configured as a launch item).
    private func openApplication(at url: URL) {
        guard NSWorkspace.shared.open(url) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开「\(url.deletingPathExtension().lastPathComponent)」"
            alert.informativeText = "系统拒绝了这次操作，可能应用已被移除。"
            alert.runModal()
            return
        }
    }

    /// A Spotlight filename hit. Separate from `openApplication` because a stale
    /// index entry (file moved/deleted since it was indexed) is the common
    /// failure here, and "系统拒绝了" would be a lie for that case.
    private func openFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "「\(url.lastPathComponent)」已不存在"
            alert.informativeText = "Spotlight 索引还没跟上：这个文件可能已被移动或删除。"
            alert.runModal()
            return
        }
        guard NSWorkspace.shared.open(url) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开「\(url.lastPathComponent)」"
            alert.informativeText = "这个类型还没有默认应用，或系统拒绝了这次操作。"
            alert.runModal()
            return
        }
    }

    /// Alfred's "just open what I typed": an absolute / `~` path or a URL.
    /// Anything else that still looks like a domain gets https:// prefixed.
    private func openDirect(_ raw: String) {
        let expanded = (raw as NSString).expandingTildeInPath
        let url: URL?
        if expanded.hasPrefix("/") {
            url = FileManager.default.fileExists(atPath: expanded)
                ? URL(fileURLWithPath: expanded) : nil
        } else if let parsed = URL(string: raw), parsed.scheme != nil {
            url = parsed
        } else if expanded.contains(".") {
            url = URL(string: "https://\(expanded)")
        } else {
            url = nil
        }
        guard let url, NSWorkspace.shared.open(url) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开「\(raw)」"
            alert.informativeText = "既不是存在的文件路径，也不是有效的网址。"
            alert.runModal()
            return
        }
    }

    /// Alfred-style system rows from the launcher. Destructive commands confirm
    /// first; failures always surface as an alert (feedback rule).
    private func performSystemCommand(_ command: SystemCommand) {
        if command.requiresConfirmation {
            // The launcher never activates the app, so without this the modal
            // would come up behind the user's frontmost window and ⏎ would not
            // reach it.
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "确定要「\(command.title)」吗？"
            alert.informativeText = command.confirmationHint
            alert.alertStyle = .warning
            alert.addButton(withTitle: command.title)
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try command.perform()
            // Empty trash is the only one whose success is not self-evident
            // (lock/sleep/restart take over the screen); confirm it with a toast.
            if command == .emptyTrash {
                CaptureToast.shared.show("已清空废纸篓", symbol: "trash")
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法执行「\(command.title)」"
            if let systemError = error as? SystemCommandError, systemError.isAuthorizationFailure {
                alert.informativeText = "请到 系统设置 → 隐私与安全性 → 自动化，" +
                    "勾选允许 JJType 控制 \(systemError.reason)，然后重试。"
                alert.addButton(withTitle: "打开设置")
                alert.addButton(withTitle: "取消")
                if alert.runModal() == .alertFirstButtonReturn,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                    NSWorkspace.shared.open(url)
                }
            } else {
                alert.informativeText = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                alert.runModal()
            }
        }
    }

    // MARK: - Launcher extras (System Settings panes / Shortcuts / ports)

    private func openSystemSettingsPane(_ pane: SystemSettingsPane) {
        guard SystemSettingsCatalog.open(pane) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开系统设置"
            alert.informativeText = "未能打开「\(pane.title)」，请手动打开 系统设置。"
            alert.runModal()
            return
        }
    }

    private func runShortcut(named name: String) {
        CaptureToast.shared.show("正在运行快捷指令「\(name)」…", symbol: "bolt.fill")
        Task { @MainActor in
            let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    try ShortcutRunner.run(name: name)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case .success:
                CaptureToast.shared.show("已运行快捷指令「\(name)」", symbol: "bolt.fill")
            case .failure(let error):
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "无法运行快捷指令「\(name)」"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    private func inspectPort(_ port: Int) {
        Task { @MainActor in
            let processes = await Task.detached(priority: .userInitiated) {
                PortProcessFinder.listeners(on: port)
            }.value
            NSApp.activate(ignoringOtherApps: true)
            guard !processes.isEmpty else {
                let alert = NSAlert()
                alert.messageText = "端口 \(port) 未被占用"
                alert.informativeText = "没有找到正在监听 TCP \(port) 的进程。"
                alert.runModal()
                return
            }
            let list = processes.map { "PID \($0.pid) · \($0.command)" }.joined(separator: "\n")
            let alert = NSAlert()
            alert.messageText = "端口 \(port) 被以下进程占用"
            alert.informativeText = "\(list)\n\n结束进程会向它发送 SIGTERM，未保存的数据可能丢失。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "结束进程")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let failures = await Task.detached(priority: .userInitiated) { () -> [String] in
                processes.compactMap { process in
                    PortProcessFinder.terminate(pid: process.pid)
                        .map { "PID \(process.pid)（\(process.command)）：\($0)" }
                }
            }.value
            if failures.isEmpty {
                CaptureToast.shared.show("已结束 \(processes.count) 个进程", symbol: "xmark.circle")
            } else {
                let failure = NSAlert()
                failure.messageText = "部分进程未能结束"
                failure.informativeText = failures.joined(separator: "\n")
                failure.runModal()
            }
        }
    }

    /// Hotkey path: the slot is the identity, the item is looked up fresh so
    /// edits take effect without re-registering anything.
    private func openLaunchItem(slot: UInt32) {
        guard let item = settingsStore.launchItems.first(where: { $0.hotkeySlot == slot }) else {
            return
        }
        perform(item)
    }

    @objc private func openLaunchItemMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let item = settingsStore.launchItems.first(where: { $0.id == id }) else { return }
        perform(item)
    }

    /// Feedback rule: a launcher that does nothing is a bug, so a failure always
    /// surfaces (the success path is the app/window that appears).
    private func perform(_ item: LaunchItem) {
        do {
            try item.open()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法打开「\(item.name)」"
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.runModal()
        }
    }

    // MARK: - Hotkey changes

    /// Re-registers the built-in actions plus every launch item, with REAL
    /// conflict detection via reregister()'s result. Triggered at launch (W1)
    /// and whenever SettingsStore persists a binding (C1).
    private func reregisterHotkeys() {
        var bindings: [UInt32: Hotkey] = [
            HotkeyManager.HotkeyID.translate.rawValue: settingsStore.translateHotkey,
            HotkeyManager.HotkeyID.correctAndTranslate.rawValue: settingsStore.correctHotkey,
            HotkeyManager.HotkeyID.capture.rawValue: settingsStore.captureHotkey,
            HotkeyManager.HotkeyID.launcher.rawValue: settingsStore.launcherHotkey,
            HotkeyManager.HotkeyID.clipboardHistory.rawValue: settingsStore.clipboardHotkey,
            HotkeyManager.HotkeyID.colorPicker.rawValue: settingsStore.colorPickerHotkey,
            HotkeyManager.HotkeyID.qrCode.rawValue: settingsStore.qrCodeHotkey,
            HotkeyManager.HotkeyID.devTool.rawValue: settingsStore.devToolHotkey,
            HotkeyManager.HotkeyID.cleaner.rawValue: settingsStore.cleanerHotkey,
            HotkeyManager.HotkeyID.selectionBar.rawValue: settingsStore.selectionBarHotkey,
            HotkeyManager.HotkeyID.recording.rawValue: settingsStore.recordingHotkey,
            HotkeyManager.HotkeyID.downloader.rawValue: settingsStore.downloaderHotkey,
            HotkeyManager.HotkeyID.pastePlainText.rawValue: settingsStore.pastePlainTextHotkey,
            HotkeyManager.HotkeyID.apiClient.rawValue: settingsStore.apiClientHotkey,
            HotkeyManager.HotkeyID.windowCapture.rawValue: settingsStore.windowCaptureHotkey,
            HotkeyManager.HotkeyID.scrollingCapture.rawValue: settingsStore.scrollingCaptureHotkey,
            HotkeyManager.HotkeyID.notes.rawValue: settingsStore.notesHotkey,
            HotkeyManager.HotkeyID.snippets.rawValue: settingsStore.snippetsHotkey,
            HotkeyManager.HotkeyID.pdfTool.rawValue: settingsStore.pdfToolHotkey,
            HotkeyManager.HotkeyID.imageBatch.rawValue: settingsStore.imageBatchHotkey,
            HotkeyManager.HotkeyID.voiceInput.rawValue: settingsStore.voiceInputHotkey,
            HotkeyManager.HotkeyID.windowLeft.rawValue: settingsStore.windowLeftHotkey,
            HotkeyManager.HotkeyID.windowRight.rawValue: settingsStore.windowRightHotkey,
            HotkeyManager.HotkeyID.windowMaximize.rawValue: settingsStore.windowMaximizeHotkey,
            HotkeyManager.HotkeyID.windowCenter.rawValue: settingsStore.windowCenterHotkey,
            HotkeyManager.HotkeyID.windowNextDisplay.rawValue: settingsStore.windowNextDisplayHotkey,
        ]
        let optionalWindowBindings: [(HotkeyManager.HotkeyID, WindowAction)] = [
            (.windowLeftThird, .leftThird),
            (.windowLeftTwoThirds, .leftTwoThirds),
            (.windowRightTwoThirds, .rightTwoThirds),
            (.windowRightThird, .rightThird),
            (.windowTopLeft, .topLeft),
            (.windowTopRight, .topRight),
            (.windowBottomLeft, .bottomLeft),
            (.windowBottomRight, .bottomRight),
            (.windowToggleOnTop, .toggleOnTop),
            (.windowRestorePrevious, .restorePrevious),
        ]
        for (id, action) in optionalWindowBindings {
            if let hotkey = settingsStore.hotkeyForWindowAction(action) {
                bindings[id.rawValue] = hotkey
            }
        }
        var names: [UInt32: String] = [
            HotkeyManager.HotkeyID.translate.rawValue: "翻译",
            HotkeyManager.HotkeyID.correctAndTranslate.rawValue: "纠正+翻译",
            HotkeyManager.HotkeyID.capture.rawValue: "截图",
            HotkeyManager.HotkeyID.launcher.rawValue: "启动器",
            HotkeyManager.HotkeyID.clipboardHistory.rawValue: "剪贴板历史",
            HotkeyManager.HotkeyID.colorPicker.rawValue: "取色",
            HotkeyManager.HotkeyID.qrCode.rawValue: "二维码",
            HotkeyManager.HotkeyID.devTool.rawValue: "开发工具",
            HotkeyManager.HotkeyID.cleaner.rawValue: "清理",
            HotkeyManager.HotkeyID.selectionBar.rawValue: "划词动作条",
            HotkeyManager.HotkeyID.recording.rawValue: "录屏",
            HotkeyManager.HotkeyID.downloader.rawValue: "下载器",
            HotkeyManager.HotkeyID.pastePlainText.rawValue: "粘贴为纯文本",
            HotkeyManager.HotkeyID.apiClient.rawValue: "API 请求",
            HotkeyManager.HotkeyID.windowCapture.rawValue: "窗口截图",
            HotkeyManager.HotkeyID.scrollingCapture.rawValue: "滚动截图",
            HotkeyManager.HotkeyID.notes.rawValue: "笔记",
            HotkeyManager.HotkeyID.snippets.rawValue: "快捷短语",
            HotkeyManager.HotkeyID.pdfTool.rawValue: "PDF 工具",
            HotkeyManager.HotkeyID.imageBatch.rawValue: "图片批处理",
            HotkeyManager.HotkeyID.voiceInput.rawValue: "语音输入",
            HotkeyManager.HotkeyID.windowLeft.rawValue: "窗口左半屏",
            HotkeyManager.HotkeyID.windowRight.rawValue: "窗口右半屏",
            HotkeyManager.HotkeyID.windowMaximize.rawValue: "窗口最大化",
            HotkeyManager.HotkeyID.windowCenter.rawValue: "窗口居中",
            HotkeyManager.HotkeyID.windowNextDisplay.rawValue: "窗口移到下一屏",
            HotkeyManager.HotkeyID.windowLeftThird.rawValue: "窗口左侧 1/3",
            HotkeyManager.HotkeyID.windowLeftTwoThirds.rawValue: "窗口左侧 2/3",
            HotkeyManager.HotkeyID.windowRightTwoThirds.rawValue: "窗口右侧 2/3",
            HotkeyManager.HotkeyID.windowRightThird.rawValue: "窗口右侧 1/3",
            HotkeyManager.HotkeyID.windowTopLeft.rawValue: "窗口左上角",
            HotkeyManager.HotkeyID.windowTopRight.rawValue: "窗口右上角",
            HotkeyManager.HotkeyID.windowBottomLeft.rawValue: "窗口左下角",
            HotkeyManager.HotkeyID.windowBottomRight.rawValue: "窗口右下角",
            HotkeyManager.HotkeyID.windowToggleOnTop.rawValue: "窗口置顶",
            HotkeyManager.HotkeyID.windowRestorePrevious.rawValue: "恢复窗口上一位置",
        ]
        for item in settingsStore.launchItems {
            guard let hotkey = item.hotkey else { continue }
            bindings[item.hotkeySlot] = hotkey
            names[item.hotkeySlot] = item.name
        }

        // Registration is per-binding: one taken combination no longer kills the
        // others, it is just named in the alert and left unbound.
        let failed = hotkeyManager.reregister(bindings)
        if !failed.isEmpty {
            let details = failed.compactMap { id -> String? in
                guard let name = names[id], let hotkey = bindings[id] else { return nil }
                return "「\(name)」\(hotkey.displayText)"
            }
            let alert = NSAlert()
            alert.messageText = "快捷键注册失败"
            alert.informativeText = "\(details.joined(separator: "、")) 已被其它应用占用，" +
                "请换一个组合键。其余快捷键不受影响。"
            alert.runModal()
        }
        // The status menu shows the current capture binding and launch items.
        rebuildStatusMenu()
    }
}
