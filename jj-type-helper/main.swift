//
//  main.swift
//  jj-type-netwatch-helper
//
//  Root launch daemon for the network watchdog's wired-suspend capability.
//  It runs `networksetup` with root privileges and exposes exactly ONE XPC
//  method, so a standard (non-admin) user can still disable / re-enable the
//  broken wired service during a failover.
//

import Foundation

let listener = NSXPCListener(machServiceName: NetWatchHelperConstants.machServiceName)
let delegate = NetWatchHelperDelegate()
listener.delegate = delegate
listener.resume()

// launchd runs this daemon on demand (MachServices), so park the main thread
// until the listener is torn down.
RunLoop.current.run()
