//
//  Vault.swift
//  jj-type
//
//  A "safe" is one AES-256 encrypted APFS sparsebundle. Unlocking mounts it
//  as an ordinary folder; locking ejects it. The passphrase is NEVER stored —
//  not in UserDefaults and not in the Keychain; every unlock requires the
//  user to type it (deliberately no Touch ID path, user decision). Only the
//  plaintext UI hint lives in UserDefaults.
//

import Foundation

nonisolated struct Vault: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var imagePath: String
    var hint: String
    /// 0 = never auto-lock; otherwise minutes of global user inactivity.
    var autoLockMinutes: Int
    var lockOnScreenLock: Bool
    var lockOnSleep: Bool
    var lockOnQuit: Bool
    /// Informational only (the image is the source of truth). Missing for
    /// records saved by builds before 1.18.0.
    var capacityMB: Int?

    init(id: UUID = UUID(),
         name: String,
         imagePath: String,
         hint: String = "",
         autoLockMinutes: Int = 15,
         lockOnScreenLock: Bool = true,
         lockOnSleep: Bool = true,
         lockOnQuit: Bool = true,
         capacityMB: Int? = nil) {
        self.id = id
        self.name = name
        self.imagePath = imagePath
        self.hint = hint
        self.autoLockMinutes = autoLockMinutes
        self.lockOnScreenLock = lockOnScreenLock
        self.lockOnSleep = lockOnSleep
        self.lockOnQuit = lockOnQuit
        self.capacityMB = capacityMB
    }

    var imageURL: URL { URL(fileURLWithPath: imagePath) }

    var capacityText: String? {
        guard let capacityMB, capacityMB > 0 else { return nil }
        let gb = Double(capacityMB) / 1024
        return gb == gb.rounded()
            ? "\(Int(gb)) GB"
            : String(format: "%.1f GB", gb)
    }
}

nonisolated enum VaultError: LocalizedError, Sendable {
    case wrongPassphrase
    case busy
    case imageMissing
    case alreadyExists
    case invalidName
    case passwordTooShort
    case mismatchPasswords
    case verificationFailed
    case copyFailed(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassphrase:
            return "密码错误，请重试"
        case .busy:
            return "保险箱正在被其他程序使用"
        case .imageMissing:
            return "找不到保险箱文件，它可能已被移动或删除"
        case .alreadyExists:
            return "目标位置已存在同名的文件或文件夹"
        case .invalidName:
            return "名称不能为空，且不能包含 / 或 :"
        case .passwordTooShort:
            return "密码至少需要 4 个字符"
        case .mismatchPasswords:
            return "两次输入的密码不一致"
        case .verificationFailed:
            return "复制校验失败，文件可能不完整"
        case .copyFailed(let detail):
            return "复制失败：\(detail)"
        case .commandFailed(let detail):
            return "操作失败：\(detail)"
        }
    }
}
