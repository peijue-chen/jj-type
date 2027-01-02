//
//  NetWatchHelperProtocol.swift
//  jj-type
//
//  The narrow XPC surface the root daemon exposes to the app. The daemon runs
//  `networksetup` with root privileges, so a standard (non-admin) user can still
//  suspend / resume the broken wired link that would otherwise keep the default
//  route off the backup Wi-Fi.
//

import Foundation

/// One method only: flip a network service on/off by its networksetup NAME
/// (not the device). The reply always arrives — `ok` is false and `error`
/// carries a readable reason when the flip could not be performed.
@objc protocol NetWatchHelperProtocol {
    func setNetworkServiceEnabled(name: String, on: Bool, reply: @escaping (Bool, String) -> Void)
}

/// Identifiers shared between the app and the helper daemon. The Mach service
/// name is what the app connects to over XPC; the plist name is what
/// `SMAppService.daemon(plistName:)` registers (the plist lives in
/// `Contents/Library/LaunchDaemons/<name>.plist`).
enum NetWatchHelperConstants {
    static let machServiceName = "com.aigens.jj-type.netwatch-helper"
    static let daemonPlistName = "com.aigens.jj-type.netwatch-helper"
}
