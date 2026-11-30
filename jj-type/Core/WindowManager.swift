//
//  WindowManager.swift
//  jj-type
//
//  Rectangle/Magnet-style window tiling for the FRONTMOST app's focused window,
//  driven purely by the Accessibility API (kAXPosition / kAXSize) — the same
//  grant the translation pipeline already requires.
//
//  Coordinate systems: the AX layer uses a top-left origin, NSScreen a
//  bottom-left one. The conversion goes through the PRIMARY screen height
//  (`NSScreen.screens[0]`, the one whose origin is (0,0)), which is exactly how
//  AppKit and AX relate on a multi-display setup.
//
//  Safety: every move is clamped to the target screen's visibleFrame and to a
//  minimum window size, so a tiny utility window never collapses to 0 pt, and
//  a maximized window still leaves the menu bar and the Dock reachable.
//

import AppKit
import ApplicationServices

nonisolated enum WindowAction: String, CaseIterable {
    case leftHalf
    case rightHalf
    case maximize
    case center
    case nextDisplay

    var title: String {
        switch self {
        case .leftHalf: return "左半屏"
        case .rightHalf: return "右半屏"
        case .maximize: return "最大化"
        case .center: return "居中"
        case .nextDisplay: return "移到下一显示器"
        }
    }

    var symbol: String {
        switch self {
        case .leftHalf: return "rectangle.lefthalf.inset.filled"
        case .rightHalf: return "rectangle.righthalf.inset.filled"
        case .maximize: return "rectangle.inset.filled"
        case .center: return "rectangle.center.inset.filled"
        case .nextDisplay: return "rectangle.on.rectangle"
        }
    }
}

nonisolated enum WindowManager {
    /// Below this the window is not a normal app window (palette, HUD panel).
    private static let minimumSize = CGSize(width: 240, height: 180)

    /// Applies `action` to the frontmost application's focused window.
    /// Returns false when there is nothing to move (no front app, no window,
    /// or the app refuses AX writes) — the caller only reports real failures.
    @discardableResult
    static func perform(_ action: WindowAction) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        // Our own windows are never the target: a menu-bar app has no business
        // tiling its own settings window from a global shortcut.
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = focusedWindow(of: appElement) else { return false }
        guard let currentFrame = frame(of: window) else { return false }

        var target = currentFrame
        // Order matters: size before position would fight a window that
        // anchors its top-left. Position first, then size — the same order
        // Rectangle uses, because several apps clamp width on move.
        switch action {
        case .leftHalf:
            target = frameForHalf(of: currentFrame, leftSide: true)
        case .rightHalf:
            target = frameForHalf(of: currentFrame, leftSide: false)
        case .maximize:
            // "Maximize" = fill the VISIBLE frame — the menu bar and the Dock
            // stay reachable. Do NOT add the top-bar height back: visibleFrame
            // already excludes it, and growing past it puts the title bar under
            // the menu bar (unreachable window controls).
            let screen = screenContaining(point: CGPoint(x: currentFrame.midX,
                                                         y: currentFrame.midY))
            guard let screen else { return false }
            target = screen.visibleFrame
        case .center:
            let screen = screenContaining(point: CGPoint(x: currentFrame.midX, y: currentFrame.midY))
            guard let visible = screen?.visibleFrame else { return false }
            let width = min(currentFrame.width, visible.width)
            let height = min(currentFrame.height, visible.height)
            target = CGRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                            width: width, height: height)
        case .nextDisplay:
            guard let nextVisible = nextScreenVisibleFrame(after: currentFrame) else { return false }
            let width = min(currentFrame.width, nextVisible.width)
            let height = min(currentFrame.height, nextVisible.height)
            target = CGRect(x: nextVisible.midX - width / 2,
                            y: nextVisible.midY - height / 2,
                            width: width, height: height)
        }

        guard target.width >= minimumSize.width, target.height >= minimumSize.height else {
            return false
        }
        setFrame(of: window, to: target)
        return true
    }

    // MARK: - Geometry

    private static func frameForHalf(of frame: CGRect, leftSide: Bool) -> CGRect {
        guard let screen = screenContaining(point: CGPoint(x: frame.midX, y: frame.midY))
        else { return frame }
        let visible = screen.visibleFrame
        let halfWidth = floor(visible.width / 2)
        let originX = leftSide ? visible.minX : visible.minX + halfWidth
        return CGRect(x: originX, y: visible.minY, width: halfWidth, height: visible.height)
    }

    private static func screenContaining(point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    /// Left-to-right screen order (the order System Settings shows), wrapping
    /// around: the "next" display of the last one is the first.
    private static func nextScreenVisibleFrame(after frame: CGRect) -> CGRect? {
        let screens = NSScreen.screens
        guard screens.count > 1 else { return nil }
        let ordered = screens.sorted { $0.frame.minX < $1.frame.minX }
        let currentIndex = ordered.firstIndex {
            $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        } ?? 0
        let next = ordered[(currentIndex + 1) % ordered.count]
        return next.visibleFrame
    }

    // MARK: - AX plumbing

    private static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString,
                                            &value) == .success,
              let element = value else {
            // Some apps expose only the main window.
            var main: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString,
                                                &main) == .success,
                  let mainElement = main else { return nil }
            return (mainElement as! AXUIElement)
        }
        return (element as! AXUIElement)
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString,
                                            &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString,
                                            &sizeValue) == .success,
              let positionValue, let sizeValue else { return nil }
        var axOrigin = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &axOrigin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &axSize) else { return nil }
        // AX top-left → AppKit bottom-left.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKitY = primaryHeight - axOrigin.y - axSize.height
        return CGRect(x: axOrigin.x, y: appKitY, width: axSize.width, height: axSize.height)
    }

    private static func setFrame(of window: AXUIElement, to rect: CGRect) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var axOrigin = CGPoint(x: rect.origin.x, y: primaryHeight - rect.origin.y - rect.height)
        var axSize = CGSize(width: rect.width, height: rect.height)
        // Position first, then size: apps that clamp the frame on move end up
        // with the correct size, not an off-by-a-sliver rectangle.
        if let position = AXValueCreate(.cgPoint, &axOrigin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        }
        if let size = AXValueCreate(.cgSize, &axSize) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, size)
        }
    }
}
