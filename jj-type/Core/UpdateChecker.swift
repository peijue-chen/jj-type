//
//  UpdateChecker.swift
//  jj-type
//
//  Lightweight GitHub Releases check (no Sparkle, no third-party dependency):
//  GET the latest release, compare its tag with the bundle version, and let
//  the caller open the release page. The manual check runs from Settings →
//  通用; an automatic check runs at most once per day and only surfaces a
//  non-intrusive menu row when a newer version exists.
//

import AppKit
import Foundation

@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(version: String, url: URL)
        case failed(String)
    }

    private static let apiURL = URL(string: "https://api.github.com/repos/peijue-chen/jj-type/releases/latest")!
    private static let lastCheckKey = "jjtype.update.lastCheck"
    private static let autoCheckKey = "jjtype.update.autoCheck"

    private(set) var state: State = .idle
    /// Called whenever `state` changes (menu rebuild / settings status refresh).
    var onChange: (() -> Void)?

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    var autoCheckEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoCheckKey) }
    }

    private var inFlight = false
    private var pendingManualCheck = false
    private var upToDateResetTask: Task<Void, Never>?

    static let didChangeNotification = Notification.Name("jjTypeUpdateStateChanged")
    /// "已是最新版本" is a transient confirmation, not a permanent status.
    private static let upToDateResetDelay: TimeInterval = 4

    private func publish() {
        onChange?()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    private init() {}

    /// Runs at launch when auto-check is enabled and the last check is older
    /// than 24 hours.
    func autoCheckIfNeeded() {
        guard autoCheckEnabled else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        if last > 0, Date().timeIntervalSince1970 - last < 86_400 { return }
        check(manual: false)
    }

    /// `manual` checks report failures / up-to-date state through `state`;
    /// automatic checks only publish a result when a newer release exists.
    func check(manual: Bool) {
        if manual {
            upToDateResetTask?.cancel()
            upToDateResetTask = nil
        }
        if inFlight {
            // An automatic check may already be running; a manual click must
            // not be swallowed silently. Queue it and show the checking state.
            guard manual else { return }
            pendingManualCheck = true
            if state != .checking {
                state = .checking
                publish()
            }
            return
        }
        inFlight = true
        pendingManualCheck = false
        if manual {
            state = .checking
            publish()
        }
        var request = URLRequest(url: Self.apiURL)
        request.timeoutInterval = 12
        // GitHub serves /releases/latest with max-age=60; URLSession.shared
        // would otherwise reuse a pre-release response for up to a minute and
        // report "up to date" right after a new version is published.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("JJType/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        Task { [weak self] in
            guard let self else { return }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "UpdateChecker", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "服务器返回异常"])
                }
                let payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                // Read after the await: a manual click may have joined while
                // the request was in flight and must still get a visible result.
                let reportAsManual = manual || self.pendingManualCheck
                if self.pendingManualCheck { self.pendingManualCheck = false }
                let latest = payload.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let current = Self.currentVersion
                if Self.compareVersions(latest, current) > 0,
                   let url = URL(string: payload.htmlURL) {
                    self.state = .available(version: latest, url: url)
                } else if reportAsManual {
                    self.state = .upToDate(current)
                    self.scheduleUpToDateReset()
                } else {
                    self.state = .idle
                }
            } catch {
                let reportAsManual = manual || self.pendingManualCheck
                if self.pendingManualCheck { self.pendingManualCheck = false }
                if reportAsManual {
                    self.state = .failed(error.localizedDescription)
                }
            }
            self.inFlight = false
            // If a manual click arrived while the request was awaiting the
            // network, it was already included in `reportAsManual` above.
            self.publish()
        }
    }

    /// Clears the transient "已是最新版本" status back to idle so it does not
    /// stay on the settings card forever.
    private func scheduleUpToDateReset() {
        upToDateResetTask?.cancel()
        upToDateResetTask = Task { [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(Self.upToDateResetDelay * 1_000_000_000))
            } catch {
                return
            }
            guard let self, case .upToDate = self.state else { return }
            self.state = .idle
            self.upToDateResetTask = nil
            self.publish()
        }
    }

    /// Numeric MAJOR.MINOR.PATCH comparison (non-numeric suffixes are ignored).
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        let left = numericParts(lhs)
        let right = numericParts(rhs)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b ? 1 : -1 }
        }
        return 0
    }

    private nonisolated static func numericParts(_ value: String) -> [Int] {
        value.split(separator: ".").map { part in
            let digits = part.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }

    private struct ReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }
}
