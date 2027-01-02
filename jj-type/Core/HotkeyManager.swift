//
//  HotkeyManager.swift
//  jj-type
//
//  Global hotkeys via Carbon RegisterEventHotKey.
//

import AppKit
import Carbon.HIToolbox

/// A user-configurable hotkey, persisted as JSON in UserDefaults.
struct Hotkey: Codable, Equatable {
    var keyCode: UInt32
    var modifierFlags: UInt

    static let defaultTranslate = Hotkey(keyCode: UInt32(kVK_ANSI_D), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    static let defaultCorrect = Hotkey(keyCode: UInt32(kVK_ANSI_E), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    static let defaultCapture = Hotkey(keyCode: UInt32(kVK_ANSI_2),
                                       modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue)
    /// Window capture: ⌘⇧1 — one key, no dragging. ⌘⇧3/4/5 belong to macOS.
    static let defaultWindowCapture = Hotkey(keyCode: UInt32(kVK_ANSI_1),
                                             modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue)
    /// Scrolling capture: ⌘⇧6, next to ⌘⇧2 (the region it stitches).
    static let defaultScrollingCapture = Hotkey(keyCode: UInt32(kVK_ANSI_6),
                                                modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue)
    /// Launcher: ⌥O ("open"). Deliberately NOT ⌥Space, which is Alfred's own
    /// default — the two apps are expected to live side by side.
    static let defaultLauncher = Hotkey(keyCode: UInt32(kVK_ANSI_O), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Clipboard history: ⌥V — the panel pastes back what you pick.
    static let defaultClipboardHistory = Hotkey(keyCode: UInt32(kVK_ANSI_V), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Screen color picker: ⌥P.
    static let defaultColorPicker = Hotkey(keyCode: UInt32(kVK_ANSI_P), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Dedicated QR window: ⌥Q.
    static let defaultQRCode = Hotkey(keyCode: UInt32(kVK_ANSI_Q), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Developer tool window: ⌥J ("JSON").
    static let defaultDevTool = Hotkey(keyCode: UInt32(kVK_ANSI_J), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Cleaner window: ⌥C ("Clean").
    static let defaultCleaner = Hotkey(keyCode: UInt32(kVK_ANSI_C), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Selection action bar ("select"): ⌥S — the explicit way to summon the
    /// chips when the automatic bar is switched off (or in apps whose AX tree
    /// exposes no selected text).
    static let defaultSelectionBar = Hotkey(keyCode: UInt32(kVK_ANSI_S), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Screen recording ("record"): ⌥R — starts the capture flow; pressing it
    /// again while recording stops and saves.
    static let defaultRecording = Hotkey(keyCode: UInt32(kVK_ANSI_R), modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Downloader window: ⌥⇧D — ⌥D is the translation window.
    static let defaultDownloader = Hotkey(keyCode: UInt32(kVK_ANSI_D),
                                          modifierFlags: NSEvent.ModifierFlags([.option, .shift]).rawValue)
    /// Paste as plain text: ⌥⇧V (⌥V is the clipboard panel).
    static let defaultPastePlainText = Hotkey(keyCode: UInt32(kVK_ANSI_V),
                                              modifierFlags: NSEvent.ModifierFlags([.option, .shift]).rawValue)
    /// API request window: ⌥A ("API").
    static let defaultAPIClient = Hotkey(keyCode: UInt32(kVK_ANSI_A),
                                         modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Quick notes: ⌥N.
    static let defaultNotes = Hotkey(keyCode: UInt32(kVK_ANSI_N),
                                     modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Text snippets: ⌥⇧X — X for "expand", the way the phrase becomes text.
    static let defaultSnippets = Hotkey(keyCode: UInt32(kVK_ANSI_X),
                                        modifierFlags: NSEvent.ModifierFlags([.option, .shift]).rawValue)
    /// PDF toolbox: ⌥F.
    static let defaultPDFTool = Hotkey(keyCode: UInt32(kVK_ANSI_F),
                                       modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Batch image processor: ⌥I.
    static let defaultImageBatch = Hotkey(keyCode: UInt32(kVK_ANSI_I),
                                          modifierFlags: NSEvent.ModifierFlags.option.rawValue)
    /// Voice input → translation: ⌥⇧T ("talk").
    static let defaultVoiceInput = Hotkey(keyCode: UInt32(kVK_ANSI_T),
                                          modifierFlags: NSEvent.ModifierFlags([.option, .shift]).rawValue)

    // Window tiling: ⌃⌥ + arrow, the Rectangle/Magnet convention. macOS ships
    // these combos free (Mission Control uses ⌃↑/↓ alone).
    static let defaultWindowLeft = Hotkey(keyCode: UInt32(kVK_LeftArrow),
                                          modifierFlags: NSEvent.ModifierFlags([.control, .option]).rawValue)
    static let defaultWindowRight = Hotkey(keyCode: UInt32(kVK_RightArrow),
                                           modifierFlags: NSEvent.ModifierFlags([.control, .option]).rawValue)
    static let defaultWindowMaximize = Hotkey(keyCode: UInt32(kVK_UpArrow),
                                              modifierFlags: NSEvent.ModifierFlags([.control, .option]).rawValue)
    static let defaultWindowCenter = Hotkey(keyCode: UInt32(kVK_DownArrow),
                                            modifierFlags: NSEvent.ModifierFlags([.control, .option]).rawValue)
    /// Shift is part of the binding so a hand slipping on ⌃⌥→ never teleports
    /// the window to another display.
    static let defaultWindowNextDisplay = Hotkey(keyCode: UInt32(kVK_RightArrow),
                                                 modifierFlags: NSEvent.ModifierFlags([.control, .option, .shift]).rawValue)

    var carbonModifiers: UInt32 {
        var carbon: UInt32 = 0
        let flags = NSEvent.ModifierFlags(rawValue: modifierFlags)
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }

    /// Human-readable representation, e.g. "⌥D".
    var displayText: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifierFlags)
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        text += Self.letter(forKeyCode: keyCode)
        return text
    }

    /// Must include at least one of ⌘/⌥/⌃ so plain typing is never swallowed.
    var isValid: Bool {
        let flags = NSEvent.ModifierFlags(rawValue: modifierFlags)
        return flags.contains(.command) || flags.contains(.option) || flags.contains(.control)
    }

    /// Keys that carry no character; `UCKeyTranslate` would render them as the
    /// useless "Key 49" fallback.
    private static let specialKeyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "⏎", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    /// Maps a virtual key code to its unshifted letter/symbol for display.
    static func letter(forKeyCode keyCode: UInt32) -> String {
        if let name = specialKeyNames[Int(keyCode)] { return name }
        // Load the current keyboard layout and translate the key code without modifiers.
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        // Optional-chain BEFORE takeRetainedValue(): the copy function may
        // return nil, and an IUO receiver would trap there.
        if let layout = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let layoutData = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData) {
            let layoutDataRef = Unmanaged<CFData>.fromOpaque(layoutData).takeUnretainedValue()
            let keyboardLayout = unsafeBitCast(CFDataGetBytePtr(layoutDataRef), to: UnsafePointer<UCKeyboardLayout>.self)
            UCKeyTranslate(keyboardLayout, UInt16(keyCode), UInt16(kUCKeyActionDisplay),
                           0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                           &deadKeyState, 4, &length, &chars)
            if length > 0, let scalar = Unicode.Scalar(chars[0]) {
                return String(Character(scalar)).uppercased()
            }
        }
        return "Key \(keyCode)"
    }
}

final class HotkeyManager {
    enum HotkeyID: UInt32, CaseIterable {
        case translate = 1
        case correctAndTranslate = 2
        case capture = 3
        case launcher = 4
        case clipboardHistory = 5
        case colorPicker = 6
        case qrCode = 7
        case devTool = 8
        case selectionBar = 9
        // 10–14: window tiling (launch items start at 100, never collide).
        case windowLeft = 10
        case windowRight = 11
        case windowMaximize = 12
        case windowCenter = 13
        case windowNextDisplay = 14
        case cleaner = 15
        case recording = 16
        case downloader = 17
        case pastePlainText = 18
        // 19–28: additional window actions (no default bindings).
        case windowLeftThird = 19
        case windowLeftTwoThirds = 20
        case windowRightTwoThirds = 21
        case windowRightThird = 22
        case windowTopLeft = 23
        case windowTopRight = 24
        case windowBottomLeft = 25
        case windowBottomRight = 26
        case windowToggleOnTop = 27
        case windowRestorePrevious = 28
        case apiClient = 29
        // 30–36: the 1.45.0 additions (window / scrolling capture, notes,
        // snippets, PDF, image batch, voice input).
        case windowCapture = 30
        case scrollingCapture = 31
        case notes = 32
        case snippets = 33
        case pdfTool = 34
        case imageBatch = 35
        case voiceInput = 36
    }

    /// Dynamic ids (launch items) start here so they can never collide with the
    /// three built-in actions.
    static let launchItemSlotRange: ClosedRange<UInt32> = 100...999

    /// 'jjty' — matches the registered EventHotKeyID signature.
    private static let signature: OSType = 0x6A_6A_74_79

    var onTranslate: (() -> Void)?
    var onCorrectAndTranslate: (() -> Void)?
    var onCapture: (() -> Void)?
    var onLauncher: (() -> Void)?
    var onClipboardHistory: (() -> Void)?
    var onColorPicker: (() -> Void)?
    var onQRCode: (() -> Void)?
    var onDevTool: (() -> Void)?
    var onCleaner: (() -> Void)?
    var onSelectionBar: (() -> Void)?
    var onRecording: (() -> Void)?
    var onDownloader: (() -> Void)?
    var onPastePlainText: (() -> Void)?
    var onAPIClient: (() -> Void)?
    var onWindowCapture: (() -> Void)?
    var onScrollingCapture: (() -> Void)?
    var onNotes: (() -> Void)?
    var onSnippets: (() -> Void)?
    var onPDFTool: (() -> Void)?
    var onImageBatch: (() -> Void)?
    var onVoiceInput: (() -> Void)?
    /// Window tiling fires with the action itself — one callback, five ids.
    var onWindowAction: ((WindowAction) -> Void)?
    /// Fires with the launch item's own hotkey slot (see `launchItemSlotRange`).
    var onLaunchItem: ((UInt32) -> Void)?

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    private var handlerInstalled = false

    init() {
        installCarbonHandler()
        // Registration is intentionally NOT done here: the caller must consume
        // reregister()'s conflict results (see AppDelegate.applicationDidFinishLaunching).
    }

    deinit {
        unregisterAll()
        // The handler holds an unretained pointer to self — leaving it
        // installed would fire into deallocated memory after a rebuild.
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    /// Registers exactly this set of bindings, replacing whatever was registered
    /// before (built-in actions *and* launch items). Ids whose combination is
    /// already taken by another app stay unregistered and come back in the
    /// result, so the caller can name them; the rest are live either way.
    @discardableResult
    func reregister(_ bindings: [UInt32: Hotkey]) -> [UInt32] {
        unregisterAll()
        var failed: [UInt32] = []
        for (id, hotkey) in bindings where !register(id: id, hotkey: hotkey) {
            failed.append(id)
        }
        return failed.sorted()
    }

    // MARK: - Carbon bridge

    private func register(id: UInt32, hotkey: Hotkey) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(hotkey.keyCode, hotkey.carbonModifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &newRef)
        guard status == noErr, let newRef else { return false }
        refs[id] = newRef
        return true
    }

    private func unregisterAll() {
        for (_, ref) in refs {
            UnregisterEventHotKey(ref)
        }
        refs.removeAll()
    }

    private func installCarbonHandler() {
        guard !handlerInstalled else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        // The Carbon callback arrives on the main thread for the application target.
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var storage = EventHotKeyID()
            guard HotkeyManager.readHotKeyID(from: event, into: &storage) == noErr else {
                return noErr
            }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            manager.dispatch(id: storage.id)
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        handlerInstalled = status == noErr
    }

    fileprivate func dispatch(id: UInt32) {
        // Carbon handler is nonisolated; hop back to the main actor for UI work.
        MainActor.assumeIsolated {
            if let hotkeyID = HotkeyID(rawValue: id) {
                switch hotkeyID {
                case .translate:
                    onTranslate?()
                case .correctAndTranslate:
                    onCorrectAndTranslate?()
                case .capture:
                    onCapture?()
                case .launcher:
                    onLauncher?()
                case .clipboardHistory:
                    onClipboardHistory?()
                case .colorPicker:
                    onColorPicker?()
                case .qrCode:
                    onQRCode?()
                case .devTool:
                    onDevTool?()
                case .cleaner:
                    onCleaner?()
                case .selectionBar:
                    onSelectionBar?()
                case .recording:
                    onRecording?()
                case .downloader:
                    onDownloader?()
                case .pastePlainText:
                    onPastePlainText?()
                case .apiClient:
                    onAPIClient?()
                case .windowCapture:
                    onWindowCapture?()
                case .scrollingCapture:
                    onScrollingCapture?()
                case .notes:
                    onNotes?()
                case .snippets:
                    onSnippets?()
                case .pdfTool:
                    onPDFTool?()
                case .imageBatch:
                    onImageBatch?()
                case .voiceInput:
                    onVoiceInput?()
                case .windowLeft:
                    onWindowAction?(.leftHalf)
                case .windowRight:
                    onWindowAction?(.rightHalf)
                case .windowMaximize:
                    onWindowAction?(.maximize)
                case .windowCenter:
                    onWindowAction?(.center)
                case .windowNextDisplay:
                    onWindowAction?(.nextDisplay)
                case .windowLeftThird:
                    onWindowAction?(.leftThird)
                case .windowLeftTwoThirds:
                    onWindowAction?(.leftTwoThirds)
                case .windowRightTwoThirds:
                    onWindowAction?(.rightTwoThirds)
                case .windowRightThird:
                    onWindowAction?(.rightThird)
                case .windowTopLeft:
                    onWindowAction?(.topLeft)
                case .windowTopRight:
                    onWindowAction?(.topRight)
                case .windowBottomLeft:
                    onWindowAction?(.bottomLeft)
                case .windowBottomRight:
                    onWindowAction?(.bottomRight)
                case .windowToggleOnTop:
                    onWindowAction?(.toggleOnTop)
                case .windowRestorePrevious:
                    onWindowAction?(.restorePrevious)
                }
            } else {
                onLaunchItem?(id)
            }
        }
    }

    /// Reads the hotkey id out of a Carbon hot-key event (typed pointer so & counts as inout).
    @discardableResult
    private static func readHotKeyID(from event: EventRef?,
                                     into pointer: UnsafeMutablePointer<EventHotKeyID>) -> OSStatus {
        GetEventParameter(event, UInt32(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil,
                          UnsafeMutableRawPointer(pointer))
    }
}
