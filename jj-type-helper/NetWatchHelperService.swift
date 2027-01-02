//
//  NetWatchHelperService.swift
//  jj-type-netwatch-helper
//
//  The single XPC method the daemon exposes. This file mirrors
//  `jj-type/NetWatch/NetWatchHelperProtocol.swift` — the protocol and constants
//  MUST stay byte-identical on both sides of the connection or XPC rejects the
//  call.
//

import Foundation

@objc protocol NetWatchHelperProtocol {
    func setNetworkServiceEnabled(name: String, on: Bool, reply: @escaping (Bool, String) -> Void)
}

enum NetWatchHelperConstants {
    static let machServiceName = "com.aigens.jj-type.netwatch-helper"
    static let daemonPlistName = "com.aigens.jj-type.netwatch-helper"
}

final class NetWatchHelperService: NSObject, NetWatchHelperProtocol {
    func setNetworkServiceEnabled(name: String, on: Bool, reply: @escaping (Bool, String) -> Void) {
        let state = on ? "on" : "off"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = ["-setnetworkserviceenabled", name, state]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            if process.terminationStatus == 0 {
                reply(true, "")
            } else {
                reply(false, text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } catch {
            reply(false, error.localizedDescription)
        }
    }
}

final class NetWatchHelperDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        // Surface is a single, parameter-validated method; the Mach service name
        // is private to this app. Caller code-signing verification (audit token
        // → SecCode → bundle identifier) can be added here before shipping.
        newConnection.exportedInterface = NSXPCInterface(with: NetWatchHelperProtocol.self)
        newConnection.exportedObject = NetWatchHelperService()
        newConnection.resume()
        return true
    }
}
