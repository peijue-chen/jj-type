//
//  WindowLevelController.swift
//  jj-type
//
//  Isolated bridge to the private SkyLight / HIServices window-level APIs used
//  by 「窗口置顶」. Resolved with dlsym at call time so a missing or renamed
//  symbol simply makes the action fail gracefully (AppDelegate shows a toast)
//  instead of crashing or blocking the build. No other code touches these
//  symbols.
//

import AppKit
import ApplicationServices
import Darwin

nonisolated enum WindowLevelController {
    private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias MainConnectionFn = @convention(c) () -> UInt32
    private typealias SetWindowLevelFn = @convention(c) (UInt32, CGWindowID, Int32) -> Int32
    private typealias GetWindowLevelFn = @convention(c) (UInt32, CGWindowID, UnsafeMutablePointer<Int32>) -> Int32

    private static let skyLightHandle: UnsafeMutableRawPointer? = {
        if let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                               RTLD_LAZY) {
            return handle
        }
        return dlopen(nil, RTLD_LAZY)
    }()

    private static let appServicesHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
               RTLD_LAZY) ?? dlopen(nil, RTLD_LAZY)
    }()

    private static let lock = NSLock()
    private struct SavedLevel {
        let level: Int32
        let pid: pid_t
    }
    /// Windows this session raised, mapped to their original level + owner.
    /// Toggling again restores that level and removes the entry.
    nonisolated(unsafe) private static var savedLevels: [CGWindowID: SavedLevel] = [:]

    private static func processID(of window: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return nil }
        return pid
    }

    /// Guards against stale cache entries whose window closed and whose
    /// CGWindowID was later reused by another window.
    private static func windowExists(_ id: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        else { return false }
        return !list.isEmpty
    }

    private static func symbol<T>(_ name: String, from handle: UnsafeMutableRawPointer?,
                                  as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    /// The CGWindowID backing an AX window element, or nil when the private
    /// lookup is unavailable.
    static func windowID(of window: AXUIElement) -> CGWindowID? {
        guard let fn = symbol("_AXUIElementGetWindow", from: appServicesHandle,
                              as: AXGetWindowFn.self) else { return nil }
        var identifier: CGWindowID = 0
        guard fn(window, &identifier) == .success, identifier != 0 else { return nil }
        return identifier
    }

    /// True when the window is currently raised by this controller.
    static func isOnTop(_ window: AXUIElement) -> Bool {
        guard let id = windowID(of: window) else { return false }
        let pid = processID(of: window)
        lock.lock()
        let saved = savedLevels[id]
        lock.unlock()
        guard let saved else { return false }
        if (pid != nil && saved.pid != pid) || !windowExists(id) {
            lock.lock()
            if savedLevels[id]?.pid == saved.pid { savedLevels.removeValue(forKey: id) }
            lock.unlock()
            return false
        }
        return true
    }

    /// Raises the window above normal windows, or restores its saved level when
    /// it is already pinned. Returns false when the private APIs are missing or
    /// rejected the write.
    @discardableResult
    static func toggleOnTop(for window: AXUIElement) -> Bool {
        guard let id = windowID(of: window),
              let mainConnection = symbol("CGSMainConnectionID", from: skyLightHandle,
                                          as: MainConnectionFn.self),
              let getLevel = symbol("CGSGetWindowLevel", from: skyLightHandle,
                                    as: GetWindowLevelFn.self),
              let setLevel = symbol("CGSSetWindowLevel", from: skyLightHandle,
                                    as: SetWindowLevelFn.self) else {
            return false
        }
        let connection = mainConnection()
        let pid = processID(of: window) ?? 0

        lock.lock()
        var saved = savedLevels[id]
        lock.unlock()
        if let entry = saved,
           (pid != 0 && entry.pid != pid) || !windowExists(id) {
            lock.lock()
            if savedLevels[id]?.pid == entry.pid { savedLevels.removeValue(forKey: id) }
            lock.unlock()
            saved = nil
        }

        if let saved {
            guard setLevel(connection, id, saved.level) == 0 else { return false }
            lock.lock()
            savedLevels.removeValue(forKey: id)
            lock.unlock()
            return true
        }

        var current: Int32 = 0
        let gotCurrent = getLevel(connection, id, &current) == 0
        let floating = Int32(CGWindowLevelForKey(.floatingWindow))
        let base = gotCurrent ? current : 0
        // Already at/above floating level: step one above so the action still
        // visibly raises the window.
        let target = base >= floating ? base + 1 : floating
        guard setLevel(connection, id, target) == 0 else { return false }
        lock.lock()
        savedLevels[id] = SavedLevel(level: base, pid: pid)
        lock.unlock()
        return true
    }
}
