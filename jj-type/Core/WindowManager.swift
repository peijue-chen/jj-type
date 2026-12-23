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
    // Added in 1.33.0 (no default hotkeys — menu / Settings only unless bound).
    case leftThird
    case leftTwoThirds
    case rightTwoThirds
    case rightThird
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case toggleOnTop
    case restorePrevious

    var title: String {
        switch self {
        case .leftHalf: return "左半屏"
        case .rightHalf: return "右半屏"
        case .maximize: return "最大化"
        case .center: return "居中"
        case .nextDisplay: return "移到下一显示器"
        case .leftThird: return "左侧 1/3"
        case .leftTwoThirds: return "左侧 2/3"
        case .rightTwoThirds: return "右侧 2/3"
        case .rightThird: return "右侧 1/3"
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomRight: return "右下角"
        case .toggleOnTop: return "置顶 / 取消置顶"
        case .restorePrevious: return "恢复上一位置"
        }
    }

    var symbol: String {
        switch self {
        case .leftHalf: return "rectangle.lefthalf.inset.filled"
        case .rightHalf: return "rectangle.righthalf.inset.filled"
        case .maximize: return "rectangle.inset.filled"
        case .center: return "rectangle.center.inset.filled"
        case .nextDisplay: return "rectangle.on.rectangle"
        case .leftThird: return "rectangle.leadingthird.inset.filled"
        case .leftTwoThirds: return "rectangle.leadingtwo-thirds.inset.filled"
        case .rightTwoThirds: return "rectangle.trailingtwo-thirds.inset.filled"
        case .rightThird: return "rectangle.trailingthird.inset.filled"
        case .topLeft: return "rectangle.topleft.inset.filled"
        case .topRight: return "rectangle.topright.inset.filled"
        case .bottomLeft: return "rectangle.bottomleft.inset.filled"
        case .bottomRight: return "rectangle.bottomright.inset.filled"
        case .toggleOnTop: return "arrow.up.to.line"
        case .restorePrevious: return "arrow.uturn.backward"
        }
    }

    /// Whether the action moves/resizes the window (geometry actions remember
    /// the previous frame for 恢复上一位置).
    var isGeometry: Bool {
        switch self {
        case .toggleOnTop, .restorePrevious: return false
        default: return true
        }
    }
}

nonisolated enum WindowManager {
    /// Below this the window is not a normal app window (palette, HUD panel).
    private static let minimumSize = CGSize(width: 240, height: 180)
    /// Per-window undo stack of previous frames (newest last, capped at 10).
    private struct SavedFrame {
        let rect: CGRect
        let date: Date
    }
    nonisolated(unsafe) private static var previousFrames: [CGWindowID: [SavedFrame]] = [:]
    private static let frameLock = NSLock()
    /// Entries older than this are dropped so a reused CGWindowID cannot
    /// restore a frame recorded for a window that was closed long ago.
    private static let frameTTL: TimeInterval = 30 * 60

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

        if action == .toggleOnTop {
            return WindowLevelController.toggleOnTop(for: window)
        }
        if action == .restorePrevious {
            guard let id = WindowLevelController.windowID(of: window) else { return false }
            frameLock.lock()
            pruneExpiredFramesLocked(for: id)
            let previous = previousFrames[id]?.last
            frameLock.unlock()
            guard let previous else { return false }
            // Keep the entry when the app rejects the write: popping first
            // consumed the stack even though the window never moved.
            guard setFrame(of: window, to: previous.rect) else { return false }
            frameLock.lock()
            if var stack = previousFrames[id],
               stack.last?.rect == previous.rect, stack.last?.date == previous.date {
                stack.removeLast()
                if stack.isEmpty { previousFrames.removeValue(forKey: id) }
                else { previousFrames[id] = stack }
            }
            frameLock.unlock()
            return true
        }

        var target = currentFrame
        // Order matters: size before position would fight a window that
        // anchors its top-left. Position first, then size — the same order
        // Rectangle uses, because several apps clamp width on move.
        switch action {
        case .leftHalf:
            target = frameForHalf(of: currentFrame, leftSide: true)
        case .rightHalf:
            target = frameForHalf(of: currentFrame, leftSide: false)
        case .leftThird, .leftTwoThirds, .rightTwoThirds, .rightThird,
             .topLeft, .topRight, .bottomLeft, .bottomRight:
            target = frameForFraction(of: currentFrame, action: action)
        case .toggleOnTop, .restorePrevious:
            return false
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
        let moved = setFrame(of: window, to: target)
        if moved, action.isGeometry, let id = WindowLevelController.windowID(of: window) {
            frameLock.lock()
            pruneExpiredFramesLocked(for: id)
            var stack = previousFrames[id] ?? []
            stack.append(SavedFrame(rect: currentFrame, date: Date()))
            if stack.count > 10 { stack.removeFirst(stack.count - 10) }
            previousFrames[id] = stack
            frameLock.unlock()
        }
        return moved
    }

    /// Caller must hold `frameLock`.
    private static func pruneExpiredFramesLocked(for id: CGWindowID) {
        guard var stack = previousFrames[id] else { return }
        let cutoff = Date().addingTimeInterval(-frameTTL)
        stack.removeAll { $0.date < cutoff }
        if stack.isEmpty { previousFrames.removeValue(forKey: id) }
        else { previousFrames[id] = stack }
    }

    private static func frameForFraction(of frame: CGRect, action: WindowAction) -> CGRect {
        guard let screen = screenContaining(point: CGPoint(x: frame.midX, y: frame.midY))
        else { return frame }
        let visible = screen.visibleFrame
        // Normalized rectangles in AppKit coordinates (origin bottom-left):
        // x ∈ [0,1], y ∈ [0,1] where y = 0.5 is the TOP half.
        let unit: (x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat)
        switch action {
        case .leftThird: unit = (0, 0, 1.0 / 3.0, 1)
        case .leftTwoThirds: unit = (0, 0, 2.0 / 3.0, 1)
        case .rightTwoThirds: unit = (1.0 / 3.0, 0, 2.0 / 3.0, 1)
        case .rightThird: unit = (2.0 / 3.0, 0, 1.0 / 3.0, 1)
        case .topLeft: unit = (0, 0.5, 0.5, 0.5)
        case .topRight: unit = (0.5, 0.5, 0.5, 0.5)
        case .bottomLeft: unit = (0, 0, 0.5, 0.5)
        case .bottomRight: unit = (0.5, 0, 0.5, 0.5)
        default: return frame
        }
        let minX = visible.minX + floor(visible.width * unit.x)
        let maxX = visible.minX + floor(visible.width * (unit.x + unit.width))
        let minY = visible.minY + floor(visible.height * unit.y)
        let maxY = visible.minY + floor(visible.height * (unit.y + unit.height))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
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

    /// CFTypeRef → AXUIElement, validated by runtime type (a blind `as!`
    /// crashes when an app returns an unexpected type for an attribute).
    private static func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }

    private static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString,
                                         &value) == .success,
           let element = axElement(value) {
            return element
        }
        // Some apps expose only the main window.
        var main: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString,
                                            &main) == .success,
              let mainElement = axElement(main) else { return nil }
        return mainElement
    }

    /// Height of the screen AX coordinates are measured from — the one whose
    /// AppKit origin is (0,0). nil when there is no usable screen (display
    /// asleep / headless): the flip would otherwise be computed against 0 and
    /// move every window to a bogus position.
    private static func primaryScreenHeight() -> CGFloat? {
        let primary = NSScreen.screens.first { $0.frame.origin == .zero }
            ?? NSScreen.screens.first
        return primary?.frame.height
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString,
                                            &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString,
                                            &sizeValue) == .success,
              let position = axValue(positionValue),
              let size = axValue(sizeValue) else { return nil }
        var axOrigin = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &axOrigin),
              AXValueGetValue(size, .cgSize, &axSize),
              let primaryHeight = primaryScreenHeight() else { return nil }
        // AX top-left → AppKit bottom-left.
        let appKitY = primaryHeight - axOrigin.y - axSize.height
        return CGRect(x: axOrigin.x, y: appKitY, width: axSize.width, height: axSize.height)
    }

    @discardableResult
    private static func setFrame(of window: AXUIElement, to rect: CGRect) -> Bool {
        guard let primaryHeight = primaryScreenHeight() else { return false }
        var axOrigin = CGPoint(x: rect.origin.x, y: primaryHeight - rect.origin.y - rect.height)
        var axSize = CGSize(width: rect.width, height: rect.height)
        // Position first, then size: apps that clamp the frame on move end up
        // with the correct size, not an off-by-a-sliver rectangle.
        var positionOK = false
        var sizeOK = false
        if let position = AXValueCreate(.cgPoint, &axOrigin) {
            positionOK = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString,
                                                      position) == .success
        }
        if let size = AXValueCreate(.cgSize, &axSize) {
            sizeOK = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString,
                                                 size) == .success
        }
        return positionOK && sizeOK
    }
}
