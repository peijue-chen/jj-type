//
//  DownloadNotifier.swift
//  jj-type
//
//  Download completion feedback: a system notification per finished file and
//  an optional "all downloads finished" action (sleep / shut down). The
//  configured action runs directly — the user opted into it in settings, so
//  no confirmation dialog is shown. Only a failed action surfaces an alert.
//

import AppKit
import Foundation
import UserNotifications

@MainActor
final class DownloadNotifier: NSObject {
    static let shared = DownloadNotifier()

    /// Invoked when the user clicks a completion notification: bring the
    /// download window forward.
    var onOpenDownloader: (() -> Void)?

    private var configured = false

    private override init() {
        super.init()
    }

    func configure() {
        guard !configured else { return }
        configured = true
        UNUserNotificationCenter.current().delegate = self
    }

    /// Asks macOS for notification permission. Called when the user turns the
    /// setting on, so the prompt appears at a deliberate moment.
    func requestAuthorizationIfNeeded() {
        configure()
        Task {
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        }
    }

    func notifyCompleted(_ record: DownloadRecord) {
        guard DownloadSettings.notifyOnComplete else { return }
        configure()
        let name = record.fileName.isEmpty
            ? (URL(string: record.urlString)?.lastPathComponent ?? "文件")
            : record.fileName
        let sizeText = record.totalBytes > 0
            ? ByteCountFormatter.string(fromByteCount: record.totalBytes, countStyle: .file)
            : ""
        let content = UNMutableNotificationContent()
        content.title = "下载完成"
        content.body = sizeText.isEmpty ? name : "\(name) · \(sizeText)"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "jjtype.download.\(record.id.uuidString)",
                                            content: content,
                                            trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
            try? await center.add(request)
        }
    }

    /// Called only when no active / queued / paused task remains. The
    /// configured action runs directly with NO confirmation dialog.
    func handleAllFinished() {
        let action = DownloadSettings.completionAction
        guard action != .none else { return }
        do {
            try (action == .sleep ? SystemCommand.sleep : SystemCommand.shutdown).perform()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = action == .sleep ? "无法进入睡眠" : "无法关机"
            failure.informativeText = error.localizedDescription
            failure.addButton(withTitle: "好")
            failure.runModal()
        }
    }
}

extension DownloadNotifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            DownloadNotifier.shared.onOpenDownloader?()
        }
        completionHandler()
    }
}
