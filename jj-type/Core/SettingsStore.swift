//
//  SettingsStore.swift
//  jj-type
//
//  Persists provider list, active provider and hotkeys in UserDefaults.
//  API keys are delegated to KeychainStore.
//

import Foundation

struct ProviderConfig: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var baseURL: String
    var model: String
}

enum ProviderError: LocalizedError {
    case notFound

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "未找到该服务配置，可能已被删除"
        }
    }
}

final class SettingsStore {
    enum Key {
        static let providers = "jjtype.providers"
        static let activeProviderId = "jjtype.activeProviderId"
        static let hotkeyTranslate = "jjtype.hotkey.translate"
        static let hotkeyCorrect = "jjtype.hotkey.correct"
        static let hotkeyCapture = "jjtype.hotkey.capture"
        static let hotkeyLauncher = "jjtype.hotkey.launcher"
        static let hotkeyClipboard = "jjtype.hotkey.clipboard"
        static let hotkeyColorPicker = "jjtype.hotkey.colorPicker"
        static let hotkeyQRCode = "jjtype.hotkey.qrCode"
        static let hotkeyDevTool = "jjtype.hotkey.devTool"
        static let hotkeyCleaner = "jjtype.hotkey.cleaner"
        static let hotkeySelectionBar = "jjtype.hotkey.selectionBar"
        static let hotkeyWindowLeft = "jjtype.hotkey.windowLeft"
        static let hotkeyWindowRight = "jjtype.hotkey.windowRight"
        static let hotkeyWindowMaximize = "jjtype.hotkey.windowMaximize"
        static let hotkeyWindowCenter = "jjtype.hotkey.windowCenter"
        static let hotkeyWindowNextDisplay = "jjtype.hotkey.windowNextDisplay"
        static let hotkeyRecording = "jjtype.hotkey.recording"
        static let hotkeyDownloader = "jjtype.hotkey.downloader"
        static let hotkeyAPIClient = "jjtype.hotkey.apiClient"
        static let hotkeyPastePlain = "jjtype.hotkey.pastePlain"
        static let hotkeyWindowLeftThird = "jjtype.hotkey.windowLeftThird"
        static let hotkeyWindowLeftTwoThirds = "jjtype.hotkey.windowLeftTwoThirds"
        static let hotkeyWindowRightTwoThirds = "jjtype.hotkey.windowRightTwoThirds"
        static let hotkeyWindowRightThird = "jjtype.hotkey.windowRightThird"
        static let hotkeyWindowTopLeft = "jjtype.hotkey.windowTopLeft"
        static let hotkeyWindowTopRight = "jjtype.hotkey.windowTopRight"
        static let hotkeyWindowBottomLeft = "jjtype.hotkey.windowBottomLeft"
        static let hotkeyWindowBottomRight = "jjtype.hotkey.windowBottomRight"
        static let hotkeyWindowToggleOnTop = "jjtype.hotkey.windowToggleOnTop"
        static let hotkeyWindowRestorePrevious = "jjtype.hotkey.windowRestorePrevious"
        static let hotkeyWindowCapture = "jjtype.hotkey.windowCapture"
        static let hotkeyScrollingCapture = "jjtype.hotkey.scrollingCapture"
        static let hotkeyNotes = "jjtype.hotkey.notes"
        static let hotkeySnippets = "jjtype.hotkey.snippets"
        static let hotkeyPDFTool = "jjtype.hotkey.pdfTool"
        static let hotkeyImageBatch = "jjtype.hotkey.imageBatch"
        static let hotkeyVoiceInput = "jjtype.hotkey.voiceInput"
        static let launcherFileSearchScope = "jjtype.launcher.fileSearch.scope"
        static let launcherFileSearchExcludeDev = "jjtype.launcher.fileSearch.excludeDev"
        static let colorHistory = "jjtype.colorPicker.history"
        static let captureSaveDirectory = "jjtype.capture.saveDirectory"
        static let captureFormat = "jjtype.capture.format"
        static let recordingFrameRate = "jjtype.recording.frameRate"
        static let recordingQuality = "jjtype.recording.quality"
        static let recordingCodec = "jjtype.recording.codec"
        static let recordingShowsCursor = "jjtype.recording.showsCursor"
        static let recordingRevealInFinder = "jjtype.recording.reveal"
        static let recordingIncludeOwnWindows = "jjtype.recording.includeOwnWindows"
        static let recordingCapturesSystemAudio = "jjtype.recording.capturesSystemAudio"
        static let recordingCapturesMicrophone = "jjtype.recording.capturesMicrophone"
        static let recordingDirectory = "jjtype.recording.directory"
        static let gifFrameRate = "jjtype.recording.gif.frameRate"
        static let gifMaxWidth = "jjtype.recording.gif.maxWidth"
        static let gifTargetMB = "jjtype.recording.gif.targetMB"
        static let accessibilityGuided = "jjtype.guided.accessibility"
        static let launchItems = "jjtype.launchItems"
        static let preferredTerminal = "jjtype.terminal.preferred"
        static let aiActions = "jjtype.aiActions"
        static let selectionBar = "jjtype.selectionBar.enabled"
        static let selectionBarBlockedApps = "jjtype.selectionBar.blockedApps"
        static let selectionBarDirectTranslate = "jjtype.selectionBar.directTranslate"
        static let inputSourceKeeper = "jjtype.inputSourceKeeper.enabled"
        static let inputSourceKeeperMode = "jjtype.inputSourceKeeper.mode"
        static let inputSourceKeeperTarget = "jjtype.inputSourceKeeper.target"
        static let netWatchConfig = "jjtype.netWatch.config"
        static let keepAwakeAllowsDisplaySleep = "jjtype.keepAwake.allowsDisplaySleep"
        static let vaults = "jjtype.vaults"
    }

    /// Fired whenever the provider list or active provider changes (menu rebuild).
    var onProvidersChanged: (() -> Void)?
    /// Fired whenever a hotkey binding changes (HotkeyManager re-registration).
    var onHotkeyChanged: (() -> Void)?
    /// Fired when a launch item is added, edited or removed (menu + hotkeys).
    var onLaunchItemsChanged: (() -> Void)?
    /// Fired when a vault is added, edited or removed (menu + settings page).
    var onVaultsChanged: (() -> Void)?

    private let defaults: UserDefaults

    // Defaulted empty so `init` can fill every one of them through
    // `refreshCachedCollections()` (an instance method, so `self` must be fully
    // initialized before it runs).
    private(set) var providers: [ProviderConfig] = []
    private(set) var activeProviderId: UUID?
    private(set) var launchItems: [LaunchItem] = []
    /// Encrypted APFS vaults. Passphrases are NOT part of this list.
    private(set) var vaults: [Vault] = []
    /// User-defined AI quick actions (shown after the built-ins).
    private(set) var aiActions: [QuickAction] = []
    /// UserDefaults keys whose blob exists but cannot be decoded. Writes to a blocked
    /// key are refused: the fallback for a failed decode is an EMPTY list, and
    /// persisting that deletes the only copy of what the app never managed to read —
    /// which is how the quick actions reset (their loader re-seeds the built-ins and
    /// saves on every launch). Cleared by the next successful read, notably the
    /// settings-backup import in `reloadFromDefaults`.
    private var blockedStoreKeys: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        refreshCachedCollections()
        seedBuiltInActions()
    }

    /// Re-reads every persisted value from UserDefaults (used after importing a
    /// settings backup) and notifies the owner callbacks. Computed properties
    /// (hotkeys, capture, recording) read defaults directly so they are already
    /// current; the decoded collections are cached and must be refreshed here.
    func reloadFromDefaults() {
        refreshCachedCollections()
        seedBuiltInActions()
        onProvidersChanged?()
        onHotkeyChanged?()
        onLaunchItemsChanged?()
        onVaultsChanged?()
    }

    /// Decodes every cached collection and recomputes which keys are write-blocked.
    /// A key that EXISTS but cannot be decoded yields an empty list in memory — which
    /// must never be persisted, or a corrupt provider/action blob turns into permanent
    /// data loss on the first edit (and for the quick actions, on the next launch,
    /// because `seedBuiltInActions()` saves).
    private func refreshCachedCollections() {
        var blocked = Set<String>()
        providers = Self.decodeList([ProviderConfig].self, forKey: Key.providers,
                                    defaults: defaults, blocked: &blocked)
        launchItems = Self.decodeList([LaunchItem].self, forKey: Key.launchItems,
                                      defaults: defaults, blocked: &blocked)
        vaults = Self.decodeList([Vault].self, forKey: Key.vaults,
                                 defaults: defaults, blocked: &blocked)
        aiActions = Self.decodeList([QuickAction].self, forKey: Key.aiActions,
                                    defaults: defaults, blocked: &blocked)
        blockedStoreKeys = blocked
        activeProviderId = defaults.string(forKey: Key.activeProviderId).flatMap(UUID.init(uuidString:))
        // Keep the invariant: active id must reference an existing provider.
        if let id = activeProviderId, !providers.contains(where: { $0.id == id }) {
            activeProviderId = nil
        }
    }

    /// `[]` on both "no key yet" and "unreadable blob"; the distinction lands in
    /// `blocked`, which is why the caller passes it in.
    private static func decodeList<T: Decodable>(_ type: [T].Type, forKey key: String,
                                                 defaults: UserDefaults,
                                                 blocked: inout Set<String>) -> [T] {
        guard let data = defaults.data(forKey: key) else { return [] }
        guard let decoded = try? JSONDecoder().decode([T].self, from: data) else {
            blocked.insert(key)
            NSLog("[JJType] \(key) blob unreadable — writes blocked until it is repaired")
            return []
        }
        return decoded
    }

    /// The built-ins (翻译 / 纠正 / 润色 / 改写) live IN the persisted list so
    /// their prompts are user-editable; missing ones (first run OR upgrade from
    /// an earlier built-in set) are slotted into their CATALOG position — a
    /// newly added built-in must not jump to the front on upgrade. User edits
    /// are never overwritten — seeding keeps the stored prompt when the id
    /// exists, and legacy shipped defaults are upgraded only while unedited.
    private func seedBuiltInActions() {
        let known = Set(aiActions.map(\.id))
        let hasMissing = QuickActionCatalog.builtIns.contains { !known.contains($0.id) }
        if hasMissing {
            let stored = Dictionary(aiActions.map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
            let customs = aiActions.filter { !QuickActionCatalog.builtInIds.contains($0.id) }
            aiActions = QuickActionCatalog.builtIns.map { stored[$0.id] ?? $0 } + customs
        }
        var changed = hasMissing
        for (index, action) in aiActions.enumerated() {
            guard let builtIn = QuickActionCatalog.builtIns.first(where: { $0.id == action.id }),
                  action.prompt != builtIn.prompt,
                  QuickActionCatalog.legacyPrompts[action.id]?.contains(action.prompt) == true
            else { continue }
            aiActions[index].prompt = builtIn.prompt
            changed = true
        }
        if changed { persistAIActions() }
    }

    /// PopClip-style selection bar (utils-7). Defaults ON.
    var selectionBarEnabled: Bool {
        get {
            defaults.object(forKey: Key.selectionBar) == nil
                ? true
                : defaults.bool(forKey: Key.selectionBar)
        }
        set { defaults.set(newValue, forKey: Key.selectionBar) }
    }

    /// Bundle ids where the chip bar must never appear (meeting software, games,
    /// anything whose own selection UI a floating bar would sit on top of).
    var selectionBarBlockedApps: [String] {
        get { defaults.stringArray(forKey: Key.selectionBarBlockedApps) ?? [] }
        set {
            guard newValue != selectionBarBlockedApps else { return }
            defaults.set(newValue, forKey: Key.selectionBarBlockedApps)
        }
    }

    /// 「快捷键直接翻译」: the selection-bar hotkey skips the chip bar and runs
    /// the built-in 翻译 action on the selection immediately. Defaults OFF
    /// (the bar is the discoverable behavior).
    var selectionBarDirectTranslate: Bool {
        get { defaults.bool(forKey: Key.selectionBarDirectTranslate) }
        set { defaults.set(newValue, forKey: Key.selectionBarDirectTranslate) }
    }

    /// 「保持输入法」: re-selects the chosen input source when macOS falls back
    /// to ABC. Defaults OFF — the keeper only runs when the user opts in.
    var inputSourceKeeperEnabled: Bool {
        get { defaults.bool(forKey: Key.inputSourceKeeper) }
        set { defaults.set(newValue, forKey: Key.inputSourceKeeper) }
    }

    /// Correction strategy for the keeper. Defaults to app-switch only, which
    /// leaves manual switches inside one app alone.
    var inputSourceKeeperMode: InputSourceKeeperMode {
        get {
            guard let raw = defaults.string(forKey: Key.inputSourceKeeperMode),
                  let mode = InputSourceKeeperMode(rawValue: raw) else { return .onAppSwitch }
            return mode
        }
        set { defaults.set(newValue.rawValue, forKey: Key.inputSourceKeeperMode) }
    }

    /// Input source ID the user chose to keep. `nil` means "auto" (Sogou).
    var inputSourceKeeperTarget: String? {
        get { defaults.string(forKey: Key.inputSourceKeeperTarget) }
        set { defaults.set(newValue, forKey: Key.inputSourceKeeperTarget) }
    }

    /// 防休眠 display policy. `true` (default) lets the screen turn off while
    /// keep-awake runs — required for a LOCKED session, otherwise caffeinate's
    /// `-d` keeps the display lit and the lock screen stays readable.
    /// The system itself still never idles into sleep either way.
    var keepAwakeAllowsDisplaySleep: Bool {
        get {
            // Default ON: protecting a locked screen matters more than keeping
            // the display awake, and the user can opt out per session.
            if defaults.object(forKey: Key.keepAwakeAllowsDisplaySleep) == nil { return true }
            return defaults.bool(forKey: Key.keepAwakeAllowsDisplaySleep)
        }
        set { defaults.set(newValue, forKey: Key.keepAwakeAllowsDisplaySleep) }
    }

    /// Network watchdog configuration. The Wi-Fi password is NOT part of this
    /// JSON — it lives in the Keychain (KeychainStore.saveWiFiPassword).
    var netWatchConfig: NetWatchConfig {
        get {
            guard let data = defaults.data(forKey: Key.netWatchConfig),
                  let decoded = try? JSONDecoder().decode(NetWatchConfig.self, from: data) else {
                return .default
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.netWatchConfig)
            }
        }
    }

    var activeProvider: ProviderConfig? {
        providers.first { $0.id == activeProviderId }
    }

    var translateHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyTranslate) ?? .defaultTranslate }
        set { saveHotkey(newValue, forKey: Key.hotkeyTranslate); onHotkeyChanged?() }
    }

    var correctHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyCorrect) ?? .defaultCorrect }
        set { saveHotkey(newValue, forKey: Key.hotkeyCorrect); onHotkeyChanged?() }
    }

    var captureHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyCapture) ?? .defaultCapture }
        set { saveHotkey(newValue, forKey: Key.hotkeyCapture); onHotkeyChanged?() }
    }

    var launcherHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyLauncher) ?? .defaultLauncher }
        set { saveHotkey(newValue, forKey: Key.hotkeyLauncher); onHotkeyChanged?() }
    }

    var clipboardHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyClipboard) ?? .defaultClipboardHistory }
        set { saveHotkey(newValue, forKey: Key.hotkeyClipboard); onHotkeyChanged?() }
    }

    var colorPickerHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyColorPicker) ?? .defaultColorPicker }
        set { saveHotkey(newValue, forKey: Key.hotkeyColorPicker); onHotkeyChanged?() }
    }

    var qrCodeHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyQRCode) ?? .defaultQRCode }
        set { saveHotkey(newValue, forKey: Key.hotkeyQRCode); onHotkeyChanged?() }
    }

    var devToolHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyDevTool) ?? .defaultDevTool }
        set { saveHotkey(newValue, forKey: Key.hotkeyDevTool); onHotkeyChanged?() }
    }

    /// ⌥C — opens the cleaner window.
    var cleanerHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyCleaner) ?? .defaultCleaner }
        set { saveHotkey(newValue, forKey: Key.hotkeyCleaner); onHotkeyChanged?() }
    }

    /// Summons the selection action bar on demand (works even when the
    /// automatic bar is disabled).
    var selectionBarHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeySelectionBar) ?? .defaultSelectionBar }
        set { saveHotkey(newValue, forKey: Key.hotkeySelectionBar); onHotkeyChanged?() }
    }

    /// ⌥R — starts a recording; pressed again while recording, stops and saves.
    var recordingHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyRecording) ?? .defaultRecording }
        set { saveHotkey(newValue, forKey: Key.hotkeyRecording); onHotkeyChanged?() }
    }

    /// ⌥⇧D — opens (or raises) the downloader window.
    var downloaderHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyDownloader) ?? .defaultDownloader }
        set { saveHotkey(newValue, forKey: Key.hotkeyDownloader); onHotkeyChanged?() }
    }

    /// ⌥A — opens (or raises) the API request window.
    var apiClientHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyAPIClient) ?? .defaultAPIClient }
        set { saveHotkey(newValue, forKey: Key.hotkeyAPIClient); onHotkeyChanged?() }
    }

    // MARK: - 1.45.0 feature hotkeys

    /// ⌘⇧1 — photograph the window under the pointer (copy + save, no dragging).
    var windowCaptureHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowCapture) ?? .defaultWindowCapture }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowCapture); onHotkeyChanged?() }
    }

    /// ⌘⇧6 — arm the overlay so the committed selection stitches a long image.
    var scrollingCaptureHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyScrollingCapture) ?? .defaultScrollingCapture }
        set { saveHotkey(newValue, forKey: Key.hotkeyScrollingCapture); onHotkeyChanged?() }
    }

    /// ⌥N — quick notes.
    var notesHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyNotes) ?? .defaultNotes }
        set { saveHotkey(newValue, forKey: Key.hotkeyNotes); onHotkeyChanged?() }
    }

    /// ⌥⇧X — text snippets.
    var snippetsHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeySnippets) ?? .defaultSnippets }
        set { saveHotkey(newValue, forKey: Key.hotkeySnippets); onHotkeyChanged?() }
    }

    /// ⌥F — PDF toolbox.
    var pdfToolHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyPDFTool) ?? .defaultPDFTool }
        set { saveHotkey(newValue, forKey: Key.hotkeyPDFTool); onHotkeyChanged?() }
    }

    /// ⌥I — batch image processor.
    var imageBatchHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyImageBatch) ?? .defaultImageBatch }
        set { saveHotkey(newValue, forKey: Key.hotkeyImageBatch); onHotkeyChanged?() }
    }

    /// ⌥⇧T — dictate into the translation window.
    var voiceInputHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyVoiceInput) ?? .defaultVoiceInput }
        set { saveHotkey(newValue, forKey: Key.hotkeyVoiceInput); onHotkeyChanged?() }
    }

    // MARK: - Window tiling hotkeys

    /// Extra window actions (thirds / quadrants / on-top / restore): optional,
    /// no default binding — nil means unassigned.
    var windowLeftThirdHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowLeftThird) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowLeftThird) }
    }
    var windowLeftTwoThirdsHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowLeftTwoThirds) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowLeftTwoThirds) }
    }
    var windowRightTwoThirdsHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowRightTwoThirds) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowRightTwoThirds) }
    }
    var windowRightThirdHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowRightThird) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowRightThird) }
    }
    var windowTopLeftHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowTopLeft) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowTopLeft) }
    }
    var windowTopRightHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowTopRight) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowTopRight) }
    }
    var windowBottomLeftHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowBottomLeft) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowBottomLeft) }
    }
    var windowBottomRightHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowBottomRight) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowBottomRight) }
    }
    var windowToggleOnTopHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowToggleOnTop) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowToggleOnTop) }
    }
    var windowRestorePreviousHotkey: Hotkey? {
        get { hotkey(forKey: Key.hotkeyWindowRestorePrevious) }
        set { setOptionalHotkey(newValue, forKey: Key.hotkeyWindowRestorePrevious) }
    }

    /// Live binding for a window action (required ones always return a value;
    /// the 1.33.0 additions return their optional binding).
    func hotkeyForWindowAction(_ action: WindowAction) -> Hotkey? {
        switch action {
        case .leftHalf: return windowLeftHotkey
        case .rightHalf: return windowRightHotkey
        case .maximize: return windowMaximizeHotkey
        case .center: return windowCenterHotkey
        case .nextDisplay: return windowNextDisplayHotkey
        case .leftThird: return windowLeftThirdHotkey
        case .leftTwoThirds: return windowLeftTwoThirdsHotkey
        case .rightTwoThirds: return windowRightTwoThirdsHotkey
        case .rightThird: return windowRightThirdHotkey
        case .topLeft: return windowTopLeftHotkey
        case .topRight: return windowTopRightHotkey
        case .bottomLeft: return windowBottomLeftHotkey
        case .bottomRight: return windowBottomRightHotkey
        case .toggleOnTop: return windowToggleOnTopHotkey
        case .restorePrevious: return windowRestorePreviousHotkey
        }
    }

    /// Sets (or clears, with nil) the binding of a window action. The five
    /// legacy actions keep their non-optional properties.
    func setHotkeyForWindowAction(_ hotkey: Hotkey?, for action: WindowAction) {
        switch action {
        case .leftHalf: if let hotkey { windowLeftHotkey = hotkey }
        case .rightHalf: if let hotkey { windowRightHotkey = hotkey }
        case .maximize: if let hotkey { windowMaximizeHotkey = hotkey }
        case .center: if let hotkey { windowCenterHotkey = hotkey }
        case .nextDisplay: if let hotkey { windowNextDisplayHotkey = hotkey }
        case .leftThird: windowLeftThirdHotkey = hotkey
        case .leftTwoThirds: windowLeftTwoThirdsHotkey = hotkey
        case .rightTwoThirds: windowRightTwoThirdsHotkey = hotkey
        case .rightThird: windowRightThirdHotkey = hotkey
        case .topLeft: windowTopLeftHotkey = hotkey
        case .topRight: windowTopRightHotkey = hotkey
        case .bottomLeft: windowBottomLeftHotkey = hotkey
        case .bottomRight: windowBottomRightHotkey = hotkey
        case .toggleOnTop: windowToggleOnTopHotkey = hotkey
        case .restorePrevious: windowRestorePreviousHotkey = hotkey
        }
    }

    var pastePlainTextHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyPastePlain) ?? .defaultPastePlainText }
        set { saveHotkey(newValue, forKey: Key.hotkeyPastePlain); onHotkeyChanged?() }
    }

    var windowLeftHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowLeft) ?? .defaultWindowLeft }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowLeft); onHotkeyChanged?() }
    }

    var windowRightHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowRight) ?? .defaultWindowRight }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowRight); onHotkeyChanged?() }
    }

    var windowMaximizeHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowMaximize) ?? .defaultWindowMaximize }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowMaximize); onHotkeyChanged?() }
    }

    var windowCenterHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowCenter) ?? .defaultWindowCenter }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowCenter); onHotkeyChanged?() }
    }

    var windowNextDisplayHotkey: Hotkey {
        get { hotkey(forKey: Key.hotkeyWindowNextDisplay) ?? .defaultWindowNextDisplay }
        set { saveHotkey(newValue, forKey: Key.hotkeyWindowNextDisplay); onHotkeyChanged?() }
    }

    /// Recent picked colors (as copied strings), newest first, capped at 12.
    var colorHistory: [String] {
        get { defaults.stringArray(forKey: Key.colorHistory) ?? [] }
        set { defaults.set(Array(newValue.prefix(12)), forKey: Key.colorHistory) }
    }

    func recordColorHistory(_ value: String) {
        var history = colorHistory.filter { $0 != value }
        history.insert(value, at: 0)
        colorHistory = history
    }

    // MARK: - Screenshot settings

    /// Defaults to ~/Pictures/JJType; created lazily when the first shot is saved.
    var captureSaveDirectory: URL {
        get {
            if let path = defaults.string(forKey: Key.captureSaveDirectory), !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return Self.defaultCaptureDirectory
        }
        set {
            guard newValue.path != captureSaveDirectory.path else { return }
            defaults.set(newValue.path, forKey: Key.captureSaveDirectory)
        }
    }

    var captureFormat: CaptureFormat {
        get {
            guard let raw = defaults.string(forKey: Key.captureFormat),
                  let format = CaptureFormat(rawValue: raw) else { return .png }
            return format
        }
        set {
            guard newValue != captureFormat else { return }
            defaults.set(newValue.rawValue, forKey: Key.captureFormat)
        }
    }

    /// Where the launcher searches file NAMES through Spotlight. `.off` removes
    /// the row type entirely.
    var launcherFileSearchScope: FileSearch.Scope {
        get {
            guard let raw = defaults.string(forKey: Key.launcherFileSearchScope),
                  let scope = FileSearch.Scope(rawValue: raw) else { return .common }
            return scope
        }
        set {
            guard newValue != launcherFileSearchScope else { return }
            defaults.set(newValue.rawValue, forKey: Key.launcherFileSearchScope)
        }
    }

    /// Drops `node_modules` / `dist` / `venv` trees from filename results.
    var launcherFileSearchExcludesDev: Bool {
        get { defaults.object(forKey: Key.launcherFileSearchExcludeDev) as? Bool ?? true }
        set {
            guard newValue != launcherFileSearchExcludesDev else { return }
            defaults.set(newValue, forKey: Key.launcherFileSearchExcludeDev)
        }
    }

    private static var defaultCaptureDirectory: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return pictures.appendingPathComponent("JJType", isDirectory: true)
    }

    // MARK: - Screen recording settings

    /// 24 / 30 / 60, default 30.
    var recordingFrameRate: Int {
        get {
            let value = defaults.integer(forKey: Key.recordingFrameRate)
            return [24, 30, 60].contains(value) ? value : 30
        }
        set { defaults.set(newValue, forKey: Key.recordingFrameRate) }
    }

    var recordingQuality: RecordingQuality {
        get {
            guard let raw = defaults.string(forKey: Key.recordingQuality),
                  let quality = RecordingQuality(rawValue: raw) else { return .medium }
            return quality
        }
        set { defaults.set(newValue.rawValue, forKey: Key.recordingQuality) }
    }

    /// HEVC by default: same sharpness at a noticeably smaller file.
    var recordingCodec: RecordingCodec {
        get {
            guard let raw = defaults.string(forKey: Key.recordingCodec),
                  let codec = RecordingCodec(rawValue: raw) else { return .hevc }
            return codec
        }
        set { defaults.set(newValue.rawValue, forKey: Key.recordingCodec) }
    }

    /// Recording the pointer is the market default and what users expect when
    /// demonstrating a workflow.
    var recordingShowsCursor: Bool {
        get {
            defaults.object(forKey: Key.recordingShowsCursor) == nil
                ? true
                : defaults.bool(forKey: Key.recordingShowsCursor)
        }
        set { defaults.set(newValue, forKey: Key.recordingShowsCursor) }
    }

    var recordingRevealInFinder: Bool {
        get { defaults.bool(forKey: Key.recordingRevealInFinder) }
        set { defaults.set(newValue, forKey: Key.recordingRevealInFinder) }
    }

    /// Off: the whole process is excluded from the recording. On: only the
    /// recording border and HUD are excluded, so JJType's own windows can be
    /// demonstrated inside the video.
    var recordingIncludeOwnWindows: Bool {
        get { defaults.bool(forKey: Key.recordingIncludeOwnWindows) }
        set { defaults.set(newValue, forKey: Key.recordingIncludeOwnWindows) }
    }

    /// Capture the system's playing audio into the recording (off by default).
    var recordingCapturesSystemAudio: Bool {
        get { defaults.bool(forKey: Key.recordingCapturesSystemAudio) }
        set { defaults.set(newValue, forKey: Key.recordingCapturesSystemAudio) }
    }

    /// Capture the microphone into the recording (off by default, macOS 15+).
    var recordingCapturesMicrophone: Bool {
        get {
            if #available(macOS 15.0, *) {
                return defaults.bool(forKey: Key.recordingCapturesMicrophone)
            }
            return false
        }
        set { defaults.set(newValue, forKey: Key.recordingCapturesMicrophone) }
    }

    /// A dedicated recording folder; nil follows the screenshot directory.
    var recordingDirectory: URL? {
        get {
            guard let path = defaults.string(forKey: Key.recordingDirectory) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            if let newValue {
                defaults.set(newValue.path, forKey: Key.recordingDirectory)
            } else {
                defaults.removeObject(forKey: Key.recordingDirectory)
            }
        }
    }

    var recordingSaveDirectory: URL { recordingDirectory ?? captureSaveDirectory }

    var gifFrameRate: Int {
        get {
            let value = defaults.integer(forKey: Key.gifFrameRate)
            return [10, 15, 20].contains(value) ? value : 15
        }
        set { defaults.set(newValue, forKey: Key.gifFrameRate) }
    }

    /// 0 = keep the recording's own width. 960 is the recommended cap: at 640
    /// px UI text alone visibly softens, and the delta encoder keeps the extra
    /// pixels far cheaper than a naive GIF encoder would.
    var gifMaxWidth: Int {
        get {
            guard defaults.object(forKey: Key.gifMaxWidth) != nil else { return 960 }
            let value = defaults.integer(forKey: Key.gifMaxWidth)
            return [0, 480, 640, 960, 1280].contains(value) ? value : 960
        }
        set { defaults.set(newValue, forKey: Key.gifMaxWidth) }
    }

    /// 0 = 自动：不设体积目标，压到质量下限（8 帧/秒、360 px）为止。
    var gifTargetMB: Int {
        get {
            guard defaults.object(forKey: Key.gifTargetMB) != nil else { return 0 }
            let value = defaults.integer(forKey: Key.gifTargetMB)
            return [0, 2, 5, 10].contains(value) ? value : 0
        }
        set { defaults.set(newValue, forKey: Key.gifTargetMB) }
    }

    var recordingOptions: RecordingOptions {
        RecordingOptions(frameRate: recordingFrameRate,
                         quality: recordingQuality,
                         codec: recordingCodec,
                         showsCursor: recordingShowsCursor,
                         includeOwnWindows: recordingIncludeOwnWindows,
                         capturesSystemAudio: recordingCapturesSystemAudio,
                         capturesMicrophone: recordingCapturesMicrophone)
    }

    var recordingConfiguration: RecordingConfiguration {
        RecordingConfiguration(options: recordingOptions,
                               directory: recordingSaveDirectory)
    }

    var gifOptions: GifExporter.Options {
        GifExporter.Options(framesPerSecond: gifFrameRate,
                            maxWidth: gifMaxWidth,
                            targetBytes: gifTargetMB * 1_000_000)
    }

    // MARK: - Providers

    /// Keychain first, then persist — on Keychain failure nothing is stored.
    /// Throws KeychainError (with OSStatus) so callers can surface the real code.
    func addProvider(_ config: ProviderConfig, apiKey: String) throws {
        try KeychainStore.saveAPIKey(apiKey, for: config.id)
        providers.append(config)
        if activeProviderId == nil { activeProviderId = config.id }
        persistProviders()
    }

    /// apiKey nil keeps the existing Keychain entry unchanged.
    /// Throws ProviderError.notFound or KeychainError (with OSStatus).
    func updateProvider(_ config: ProviderConfig, apiKey: String?) throws {
        guard let index = providers.firstIndex(where: { $0.id == config.id }) else {
            throw ProviderError.notFound
        }
        if let apiKey {
            try KeychainStore.saveAPIKey(apiKey, for: config.id)
        }
        providers[index] = config
        persistProviders()
    }

    func deleteProvider(id: UUID) {
        providers.removeAll { $0.id == id }
        KeychainStore.deleteAPIKey(for: id)
        // Plan §8: deleting the active provider CLEARS the active selection
        // (the user re-picks via menu or settings) instead of auto-filling.
        if activeProviderId == id { activeProviderId = nil }
        persistProviders()
    }

    func setActiveProvider(id: UUID) {
        guard providers.contains(where: { $0.id == id }) else { return }
        activeProviderId = id
        defaults.set(id.uuidString, forKey: Key.activeProviderId)
        onProvidersChanged?()
    }

    // MARK: - Launch items

    /// First free hotkey slot; slots are 100...999 so they never collide with the
    /// built-in actions. When the range is exhausted the numbering continues past
    /// it — reusing `upperBound` would give two items the same slot (and the
    /// hotkey would only ever reach the first one).
    var nextLaunchHotkeySlot: UInt32 {
        let used = Set(launchItems.map(\.hotkeySlot))
        if let free = HotkeyManager.launchItemSlotRange.first(where: { !used.contains($0) }) {
            return free
        }
        return (used.max() ?? HotkeyManager.launchItemSlotRange.upperBound) + 1
    }

    func addLaunchItem(_ item: LaunchItem) {
        launchItems.append(item)
        persistLaunchItems()
    }

    /// Replaces the stored item with the same id; ignored when it was removed
    /// while the editor was open.
    func updateLaunchItem(_ item: LaunchItem) {
        guard let index = launchItems.firstIndex(where: { $0.id == item.id }) else { return }
        guard launchItems[index] != item else { return }
        launchItems[index] = item
        persistLaunchItems()
    }

    func deleteLaunchItem(id: UUID) {
        let before = launchItems.count
        launchItems.removeAll { $0.id == id }
        guard launchItems.count != before else { return }
        persistLaunchItems()
    }

    // MARK: - Vaults

    func addVault(_ vault: Vault) {
        vaults.append(vault)
        persistVaults()
    }

    /// Replaces the stored vault with the same id; ignored when it was removed
    /// while the editor was open.
    func updateVault(_ vault: Vault) {
        guard let index = vaults.firstIndex(where: { $0.id == vault.id }) else { return }
        guard vaults[index] != vault else { return }
        vaults[index] = vault
        persistVaults()
    }

    /// Removes the record only — the encrypted image is NEVER deleted here.
    func deleteVault(id: UUID) {
        let before = vaults.count
        vaults.removeAll { $0.id == id }
        guard vaults.count != before else { return }
        persistVaults()
    }

    // MARK: - AI quick actions

    /// Custom quick actions; the panel re-reads them on every show, so no
    /// change callback is needed.
    func addAIAction(_ action: QuickAction) {
        aiActions.append(action)
        persistAIActions()
    }

    func updateAIAction(_ action: QuickAction) {
        guard let index = aiActions.firstIndex(where: { $0.id == action.id }) else { return }
        guard aiActions[index] != action else { return }
        aiActions[index] = action
        persistAIActions()
    }

    func deleteAIAction(id: UUID) {
        // Built-ins are editable but never deletable.
        guard !QuickActionCatalog.builtInIds.contains(id) else { return }
        let before = aiActions.count
        aiActions.removeAll { $0.id == id }
        guard aiActions.count != before else { return }
        persistAIActions()
    }

    /// Reorders a quick action; the chip bar renders actions in list order, so
    /// this IS the chip order. `delta` is ±1 and clamps at both ends.
    func moveAIAction(id: UUID, delta: Int) {
        guard delta != 0,
              let from = aiActions.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(from + delta, 0), aiActions.count - 1)
        guard to != from else { return }
        let moved = aiActions.remove(at: from)
        aiActions.insert(moved, at: to)
        persistAIActions()
    }

    private func persistAIActions() {
        guard !writesBlocked(forKey: Key.aiActions) else { return }
        if let data = try? JSONEncoder().encode(aiActions) {
            defaults.set(data, forKey: Key.aiActions)
        }
    }

    // MARK: - Finder toolbar terminal

    /// Preferred terminal bundle id for the Finder-toolbar "open terminal"
    /// action; nil = auto (iTerm2 when installed, else Terminal.app). Invalid
    /// or uninstalled values fall back at use time, so nothing is ever broken.
    var preferredTerminalRawValue: String? {
        get { defaults.string(forKey: Key.preferredTerminal) }
        set {
            guard newValue != preferredTerminalRawValue else { return }
            defaults.set(newValue, forKey: Key.preferredTerminal)
        }
    }

    // MARK: - First-run guidance flag

    var accessibilityGuidedShown: Bool {
        get { defaults.bool(forKey: Key.accessibilityGuided) }
        set { defaults.set(newValue, forKey: Key.accessibilityGuided) }
    }

    // MARK: - Private

    private func persistProviders() {
        if !writesBlocked(forKey: Key.providers),
           let data = try? JSONEncoder().encode(providers) {
            defaults.set(data, forKey: Key.providers)
            defaults.set(activeProviderId?.uuidString, forKey: Key.activeProviderId)
        }
        onProvidersChanged?()
    }

    private func persistLaunchItems() {
        if !writesBlocked(forKey: Key.launchItems),
           let data = try? JSONEncoder().encode(launchItems) {
            defaults.set(data, forKey: Key.launchItems)
        }
        onLaunchItemsChanged?()
    }

    private func persistVaults() {
        if !writesBlocked(forKey: Key.vaults),
           let data = try? JSONEncoder().encode(vaults) {
            defaults.set(data, forKey: Key.vaults)
        }
        onVaultsChanged?()
    }

    /// True when this key holds a blob the app could not decode, in which case the
    /// in-memory list is an EMPTY FALLBACK rather than the user's data and writing it
    /// back would destroy what a repair (or a settings-backup import) could recover.
    private func writesBlocked(forKey key: String) -> Bool {
        guard blockedStoreKeys.contains(key) else { return false }
        NSLog("[JJType] \(key) 未保存：本地存储内容无法解析，修复或导入备份后可恢复")
        return true
    }

    private func hotkey(forKey key: String) -> Hotkey? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Hotkey.self, from: data)
    }

    private func saveHotkey(_ hotkey: Hotkey, forKey key: String) {
        if let data = try? JSONEncoder().encode(hotkey) {
            defaults.set(data, forKey: key)
        }
    }

    private func setOptionalHotkey(_ hotkey: Hotkey?, forKey key: String) {
        if let hotkey {
            saveHotkey(hotkey, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        onHotkeyChanged?()
    }
}
