//
//  TextCaptureService.swift
//  jj-type
//
//  Captures the current text selection — Accessibility-first (It10 #5):
//  the system-wide focused element's kAXSelectedTextAttribute is read directly
//  (no clipboard touch, no synthetic ⌘C). The AX query runs on a background
//  queue with a 1.2 s messaging timeout (It11 #1: a synchronous main-thread
//  query with the default 6 s global timeout stalled the whole UI when the
//  target app was busy — the "hotkey fails to open the window" bug). Only when
//  AX itself is unavailable does the legacy snapshot → ⌘C → changeCount-poll
//  fallback run (main queue, bounded ticks). That synthetic ⌘C waits for the
//  hotkey's physical modifiers to be released first — while ⌥ is still down
//  the target app receives ⌥⌘C instead of ⌘C and copies nothing, which made
//  hotkey captures time out on apps that need the fallback (browsers /
//  Electron) even though a manual ⌘C worked.
//
//  ClipboardPolicy decides whether that fallback may keep what it copied:
//  explicit user commands (hotkeys) keep it, while PASSIVE detection (the
//  selection bar watching every drag) must leave the pasteboard exactly as it
//  was — a drag that silently replaced the user's clipboard made their own ⌘C
//  appear to "copy the wrong characters".
//

import AppKit
import ApplicationServices
import CoreGraphics

enum CaptureError: LocalizedError, Equatable {
    case accessibilityNotGranted
    case emptySelection
    case timeout

    var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            return "未获得辅助功能权限，无法抓取选中文本"
        case .emptySelection:
            return "未检测到选中文本，请先选中要处理的内容"
        case .timeout:
            return "抓取选中文本超时，请重试"
        }
    }
}

final class TextCaptureService {
    /// What the synthetic-⌘C fallback is allowed to leave on the pasteboard.
    enum ClipboardPolicy {
        /// Explicit user action (hotkey / panel): the captured text may stay.
        case keep
        /// Passive detection (drag watching): restore the previous contents,
        /// so simply selecting text never rewrites the user's clipboard.
        case restore
    }

    private let pollInterval: TimeInterval = 0.02
    private let modifierPollInterval: TimeInterval = 0.015
    private let modifierReleaseTimeout: TimeInterval = 0.6
    private static let shortcutModifiers: CGEventFlags = [.maskCommand, .maskAlternate,
                                                           .maskControl, .maskShift]
    private let axQueue = DispatchQueue(label: "com.aigens.jj-type.axcapture", qos: .userInitiated)
    /// Bounds every AX IPC round-trip so a busy target app cannot stall us.
    private let axTimeout: TimeInterval = 1.2

    private enum AXSelection {
        case text(String)
        case noSelection
        case unavailable
    }

    /// Entry point for both hotkey flows. Returns on the main actor.
    func captureSelectedText(timeout: TimeInterval = 1.0,
                             clipboardPolicy: ClipboardPolicy = .keep,
                             completion: @escaping @MainActor (Result<String, CaptureError>) -> Void) {
        // Defensive entry check (AppDelegate gates upstream; keep the error case reachable).
        guard AccessibilityPermission.isGranted else {
            completion(.failure(.accessibilityNotGranted))
            return
        }

        // AX IPC goes to a background queue — the main thread (and any UI we
        // already ordered front) stays responsive while it resolves.
        axQueue.async { [axTimeout] in
            let selection = Self.axSelection(timeout: Float(axTimeout))
            DispatchQueue.main.async {
                switch selection {
                case .text(let raw):
                    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    completion(text.isEmpty ? .failure(.emptySelection) : .success(text))
                case .noSelection:
                    // AX works and reports nothing selected → manual-input mode.
                    // Never simulate ⌘C here — that is what copied caret text.
                    completion(.failure(.emptySelection))
                case .unavailable:
                    self.legacyClipboardCapture(timeout: timeout, policy: clipboardPolicy,
                                                completion: completion)
                }
            }
        }
    }

    // MARK: - Accessibility-first capture

    /// Pure C-API call, no state — safe to run nonisolated on the AX queue.
    private nonisolated static func axSelection(timeout: Float) -> AXSelection {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString,
                                            &focusedRef) == .success,
              // The value comes from another process: verify the CF type before
              // the cast, so a misbehaving app cannot crash us.
              let focusedValue = focusedRef,
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else {
            return .unavailable
        }
        let focused = focusedValue as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, timeout)
        var selectedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString,
                                                   &selectedRef)
        switch status {
        case .success:
            if let selected = selectedRef as? String {
                return .text(selected)
            }
            return .noSelection
        case .attributeUnsupported, .apiDisabled, .cannotComplete,
             .notImplemented, .failure:
            // App does not expose AX selected text (terminals, some Electron
            // views) — fall back to the clipboard flow. `.failure` and
            // `.notImplemented` used to fall into `default` and were reported
            // as "nothing selected", so the synthetic-⌘C fallback never ran.
            return .unavailable
        default:
            // e.g. kAXErrorNoValue: the attribute exists but nothing is selected.
            return .noSelection
        }
    }

    // MARK: - Legacy clipboard fallback

    private func legacyClipboardCapture(timeout: TimeInterval,
                                        policy: ClipboardPolicy,
                                        completion: @escaping @MainActor (Result<String, CaptureError>) -> Void) {
        // Hotkey-triggered captures fire on keyDown, while the hotkey's own
        // modifiers are still physically held. Posting ⌘C then reaches the
        // target app as ⌥⌘C (or similar) and copies nothing — the capture
        // then timed out even though the selection was perfectly valid.
        waitForModifiersReleased(until: Date().addingTimeInterval(modifierReleaseTimeout)) {
            let pasteboard = NSPasteboard.general
            // Snapshot BEFORE the synthetic ⌘C: this is what `restore` puts back.
            let snapshot = policy == .restore ? PasteboardSnapshot(pasteboard) : nil
            if policy == .restore {
                // Keep the transient write (and its restore) out of the
                // clipboard history — the user never asked to copy anything.
                ClipboardHistoryService.shared.beginTransientCapture()
            }
            let previousCount = pasteboard.changeCount

            self.postCommandC()

            let deadline = Date().addingTimeInterval(timeout)
            self.pollPasteboard(pasteboard, previousCount: previousCount, deadline: deadline) { [weak self] result, raw, count in
                if let snapshot {
                    let restored = self?.restoreIfUntouched(snapshot, raw: raw, count: count,
                                                            previousCount: previousCount,
                                                            pasteboard: pasteboard) ?? false
                    // More than one write inside the window = the user (or another
                    // app) copied too: that copy is real, so let the recorder keep it.
                    ClipboardHistoryService.shared.endTransientCapture(
                        recordCurrent: !restored && count > previousCount + 1)
                }
                completion(result)
            }
        }
    }

    /// Polls the HID modifier state until every shortcut modifier is up.
    /// Bounded so a stuck key can never hang the capture chain; the synthetic
    /// copy is still posted as a best effort once the deadline passes.
    private func waitForModifiersReleased(until deadline: Date,
                                          completion: @escaping @MainActor () -> Void) {
        let held = CGEventSource.flagsState(.hidSystemState)
            .intersection(Self.shortcutModifiers)
        if held.isEmpty || Date() >= deadline {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + modifierPollInterval) {
            self.waitForModifiersReleased(until: deadline, completion: completion)
        }
    }

    /// Puts the snapshot back ONLY when our synthetic ⌘C was the sole write:
    /// `previousCount + 1` means "one write happened", any higher count means
    /// the user (or another app) copied meanwhile — restoring then would
    /// overwrite that fresh copy, which is exactly the bug being fixed.
    /// `raw` is the string the copy produced (nil when the app copied a
    /// non-text payload, e.g. an image selection) — compared as an Optional so
    /// those payloads are restored too.
    @discardableResult
    private func restoreIfUntouched(_ snapshot: PasteboardSnapshot,
                                    raw: String?,
                                    count: Int,
                                    previousCount: Int,
                                    pasteboard: NSPasteboard) -> Bool {
        guard count == previousCount + 1,
              pasteboard.string(forType: .string) == raw else { return false }
        snapshot.apply(to: pasteboard)
        return true
    }

    private func pollPasteboard(_ pasteboard: NSPasteboard,
                                previousCount: Int,
                                deadline: Date,
                                completion: @escaping @MainActor (Result<String, CaptureError>, String?, Int) -> Void) {
        // Strong self on purpose: the poll chain MUST reach a completion (the
        // ⌥E pipeline awaits it in a continuation — a dropped callback would
        // hang the panel forever). The deadline bounds the retention.
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            let count = pasteboard.changeCount
            if count != previousCount {
                // Optional on purpose: nil = the copy produced no text (image
                // selection), which the restore path must still recognise.
                let raw = pasteboard.string(forType: .string)
                let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    completion(.failure(.emptySelection), raw, count)
                } else {
                    completion(.success(text), raw, count)
                }
            } else if Date() < deadline {
                self.pollPasteboard(pasteboard, previousCount: previousCount,
                                    deadline: deadline, completion: completion)
            } else {
                completion(.failure(.timeout), nil, count)
            }
        }
    }

    /// Synthesizes ⌘C key-down/key-up to the session event tap (needs Accessibility).
    private func postCommandC() {
        let keyCodeC: CGKeyCode = 8
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeC, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeC, keyDown: false)
        keyDown?.flags = CGEventFlags.maskCommand
        keyUp?.flags = CGEventFlags.maskCommand
        keyDown?.post(tap: .cgSessionEventTap)
        keyUp?.post(tap: .cgSessionEventTap)
    }
}

/// Full pasteboard contents (every item, every type) captured before a
/// transient synthetic ⌘C, so it can be put back byte-for-byte.
private struct PasteboardSnapshot {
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
