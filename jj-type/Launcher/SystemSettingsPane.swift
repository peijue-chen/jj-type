//
//  SystemSettingsPane.swift
//  jj-type
//
//  Quick jumps to macOS System Settings panes from the launcher. Each entry
//  carries the modern (Ventura+) URL scheme first and an older fallback so a
//  missing extension still lands on the right pane on older systems.
//

import AppKit

struct SystemSettingsPane: Identifiable {
    let id: String
    let title: String
    let keywords: String
    let urls: [String]

    var detail: String { "系统设置" }
    var icon: NSImage? {
        NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: title)
    }
}

enum SystemSettingsCatalog {
    static let all: [SystemSettingsPane] = [
        pane("wifi", "Wi-Fi", "wifi 无线网络 无线网 网络",
             "x-apple.systempreferences:com.apple.WiFi-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.network?Wi-Fi"),
        pane("network", "网络", "network 网络 dns vpn",
             "x-apple.systempreferences:com.apple.Network-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.network"),
        pane("bluetooth", "蓝牙", "bluetooth 蓝牙",
             "x-apple.systempreferences:com.apple.Bluetooth-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.bluetooth"),
        pane("notifications", "通知", "notification 通知 提醒",
             "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.notifications"),
        pane("sound", "声音", "sound audio 声音 音频 音量",
             "x-apple.systempreferences:com.apple.Sound-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.sound"),
        pane("focus", "专注模式", "focus dnd 勿扰 专注",
             "x-apple.systempreferences:com.apple.Focus-Settings.extension"),
        pane("screenTime", "屏幕使用时间", "screen time 屏幕使用时间",
             "x-apple.systempreferences:com.apple.ScreenTime-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.screentime"),
        pane("general", "通用", "general 通用 关于 软件更新 储存空间",
             "x-apple.systempreferences:com.apple.General-Settings.extension"),
        pane("softwareUpdate", "软件更新", "software update 软件更新 系统更新",
             "x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.softwareupdate"),
        pane("appearance", "外观", "appearance 外观 深浅色 深色模式",
             "x-apple.systempreferences:com.apple.Appearance-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.general?appearance"),
        pane("desktop", "桌面与程序坞", "desktop dock 桌面 程序坞 mag",
             "x-apple.systempreferences:com.apple.Desktop-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.dock"),
        pane("displays", "显示器", "display monitor resolution 显示器 分辨率",
             "x-apple.systempreferences:com.apple.Displays-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.displays"),
        pane("wallpaper", "墙纸", "wallpaper 墙纸 壁纸",
             "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.desktopscreeneffect"),
        pane("lockScreen", "锁定屏幕", "lock screen 锁屏 锁定屏幕",
             "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.security?General"),
        pane("battery", "电池", "battery power 电池 电源",
             "x-apple.systempreferences:com.apple.Battery-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.energysaver"),
        pane("users", "用户与群组", "users groups account 用户 账户",
             "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.users"),
        pane("accessibility", "辅助功能", "accessibility 辅助功能",
             "x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.universalaccess"),
        pane("controlCenter", "控制中心", "control center 控制中心 菜单栏",
             "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.dock?ControlCenter"),
        pane("siri", "Siri 与聚焦", "siri spotlight 聚焦",
             "x-apple.systempreferences:com.apple.Siri-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.siri"),
        pane("privacy", "隐私与安全性", "privacy security 隐私 安全性 权限 辅助功能",
             "x-apple.systempreferences:com.apple.PrivacySecurity.extension",
             "x-apple.systempreferences:com.apple.preference.security"),
        pane("keyboard", "键盘", "keyboard 键盘 输入法 快捷键",
             "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.keyboard"),
        pane("trackpad", "触控板", "trackpad 触控板",
             "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.trackpad"),
        pane("mouse", "鼠标", "mouse 鼠标",
             "x-apple.systempreferences:com.apple.Mouse-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.mouse"),
        pane("printers", "打印机与扫描仪", "printer scanner 打印机 扫描仪",
             "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.printfax"),
        pane("sharing", "共享", "sharing 共享 airdrop 隔空投送",
             "x-apple.systempreferences:com.apple.Sharing-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.sharing"),
        pane("timeMachine", "时间机器", "time machine backup 时间机器 备份",
             "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.timemachine"),
        pane("startupDisk", "启动磁盘", "startup disk 启动磁盘",
             "x-apple.systempreferences:com.apple.Startup-Disk-Settings.extension",
             "x-apple.systempreferences:com.apple.preference.startupdisk"),
    ]

    private static func pane(_ id: String, _ title: String, _ keywords: String,
                             _ urls: String...) -> SystemSettingsPane {
        SystemSettingsPane(id: id, title: title,
                           keywords: "\(title.lowercased()) \(keywords)", urls: urls)
    }

    /// Tries each URL until one is accepted by the system.
    static func open(_ pane: SystemSettingsPane) -> Bool {
        for raw in pane.urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return true }
        }
        return false
    }
}
