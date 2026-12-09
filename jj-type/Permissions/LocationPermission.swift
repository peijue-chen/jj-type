//
//  LocationPermission.swift
//  jj-type
//
//  Location authorization — required ONLY to read the current Wi-Fi SSID.
//  Since macOS 14.4 the system redacts SSIDs for processes without the grant:
//  `networksetup -getairportnetwork` answers "You are not associated with an
//  AirPort network" and system_profiler shows "<redacted>" on a perfectly
//  connected radio, which also silently broke the watchdog's backup-SSID
//  verification. Location data itself is never requested or used.
//

import AppKit
import CoreLocation

@MainActor
final class LocationPermission: NSObject, CLLocationManagerDelegate {
    static let shared = LocationPermission()

    private let manager = CLLocationManager()

    private override init() {
        super.init()
        // The delegate must be installed before any prompt is requested,
        // otherwise the user's decision arrives with nobody listening and the
        // settings page could not refresh itself.
        manager.delegate = self
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }

    var isAuthorized: Bool {
        status == .authorized || status == .authorizedAlways
    }

    /// Safe to call repeatedly: macOS ignores the request once the user has
    /// decided, so both the auto-trigger on page entry and the button can use
    /// this unconditionally.
    func request() {
        guard manager.authorizationStatus == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
    }

    func openSystemSettings() {
        let modern = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocationServices"
        let legacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"
        if let url = URL(string: modern), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: legacy) {
            NSWorkspace.shared.open(url)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .locationAuthorizationChanged, object: nil)
        }
    }
}

extension Notification.Name {
    static let locationAuthorizationChanged = Notification.Name("jjtype.locationAuthorizationChanged")
}
