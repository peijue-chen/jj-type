//
//  SpeechPermission.swift
//  jj-type
//
//  Speech-input TCC probe + Chinese guidance window. Dictation needs TWO
//  independent grants: 语音识别 (Speech Recognition) and 麦克风 (Microphone).
//  Either one missing makes recognition answer nothing at all, so `isGranted`
//  requires both and the guide names each one separately.
//
//  Unlike Screen Recording these take effect immediately (no relaunch), but — the
//  real user-facing trap — a grant the user once DENIED never prompts again: both
//  APIs answer `.denied` forever and no in-app call can re-open the dialog. The
//  guide says that outright and points at 系统设置 instead of offering a button
//  that silently does nothing.
//
//  Every prompt and answer lands in speech.log: a release build's NSLog is
//  invisible on this machine, so "点了麦克风按钮没反应" would have no channel.
//

import AVFoundation
import AppKit
import Speech

enum SpeechPermission {
    /// One grant's TCC state, with the Chinese wording the guide rows show.
    nonisolated enum Grant: Equatable, Sendable {
        case authorized
        case notDetermined
        case denied
        case restricted

        var label: String {
            switch self {
            case .authorized: return "已授权"
            case .notDetermined: return "未决定"
            case .denied: return "已拒绝"
            case .restricted: return "受限"
            }
        }

        /// The user (or a policy profile) already said no: only 系统设置 can change
        /// it, `request()` will never prompt again.
        var isBlocked: Bool { self == .denied || self == .restricted }

        static func speech(_ status: SFSpeechRecognizerAuthorizationStatus) -> Grant {
            switch status {
            case .authorized: return .authorized
            case .notDetermined: return .notDetermined
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .restricted
            }
        }

        static func capture(_ status: AVAuthorizationStatus) -> Grant {
            switch status {
            case .authorized: return .authorized
            case .notDetermined: return .notDetermined
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .restricted
            }
        }
    }

    /// The two required grants.
    nonisolated enum Kind: String, CaseIterable, Sendable {
        case speech
        case microphone

        var title: String {
            switch self {
            case .speech: return "语音识别"
            case .microphone: return "麦克风"
            }
        }

        var purpose: String {
            switch self {
            case .speech: return "把说话的内容转成文字"
            case .microphone: return "采集麦克风的声音"
            }
        }
    }

    /// Immutable snapshot of both grants.
    nonisolated struct State: Equatable, Sendable {
        var speech: Grant
        var microphone: Grant

        var isGranted: Bool { speech == .authorized && microphone == .authorized }

        func grant(for kind: Kind) -> Grant {
            switch kind {
            case .speech: return speech
            case .microphone: return microphone
            }
        }

        /// Already refused / policy-blocked: re-requesting is pointless.
        var blockedKinds: [Kind] { Kind.allCases.filter { grant(for: $0).isBlocked } }

        var hasBlocked: Bool { !blockedKinds.isEmpty }

        /// Still able to show a system prompt.
        var pendingKinds: [Kind] { Kind.allCases.filter { grant(for: $0) == .notDetermined } }

        var summary: String { "语音识别=\(speech.label) 麦克风=\(microphone.label)" }
    }

    // MARK: - Probe

    /// `nonisolated` on purpose: a settings page, a hotkey handler or a background
    /// task may all ask the same question, and both APIs are pure reads.
    nonisolated static func check() -> State {
        State(speech: Grant.speech(SFSpeechRecognizer.authorizationStatus()),
              microphone: Grant.capture(AVCaptureDevice.authorizationStatus(for: .audio)))
    }

    /// Both grants present — the only state in which dictation can work.
    nonisolated static var isGranted: Bool { check().isGranted }

    // MARK: - Request

    /// Prompts for whichever grant is still undecided (语音识别 first, then 麦克风)
    /// and reports the resulting state on the main actor. Safe to call repeatedly:
    /// a grant the user already decided answers immediately without a prompt.
    static func request(_ completion: @escaping @MainActor @Sendable (State) -> Void) {
        let before = check()
        guard !before.isGranted else {
            completion(before)
            return
        }
        SpeechPermission.log("request: \(before.summary)")
        requestSpeech(before) { afterSpeech in
            SpeechPermission.requestMicrophone(afterSpeech) { finalState in
                SpeechPermission.log("request: finished — \(finalState.summary)")
                completion(finalState)
            }
        }
    }

    private static func requestSpeech(_ state: State,
                                     _ next: @escaping @MainActor @Sendable (State) -> Void) {
        guard state.speech == .notDetermined else {
            next(state)
            return
        }
        // CRASH WARNING: without NSSpeechRecognitionUsageDescription in Info.plist
        // this call terminates the process (Apple documents it as fatal) — the key
        // must ship. The completion block is explicitly NOT guaranteed to run on
        // the main queue, so hop before touching anything isolated.
        SFSpeechRecognizer.requestAuthorization { status in
            let grant = Grant.speech(status)
            Task { @MainActor in
                SpeechPermission.log("语音识别 prompt answered: \(grant.label)")
                var updated = SpeechPermission.check()
                updated.speech = grant
                next(updated)
            }
        }
    }

    private static func requestMicrophone(_ state: State,
                                          _ completion: @escaping @MainActor @Sendable (State) -> Void) {
        guard state.microphone == .notDetermined else {
            completion(state)
            return
        }
        // Also answered on an arbitrary queue.
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                SpeechPermission.log("麦克风 prompt answered: \(granted)")
                completion(SpeechPermission.check())
            }
        }
    }

    // MARK: - System Settings

    nonisolated enum Pane {
        case speech
        case microphone

        /// Modern (Ventura+) pane first, legacy path as fallback — same order as every
        /// other permission file in this app.
        var urls: [String] {
            switch self {
            case .speech:
                return [
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_SpeechRecognition",
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition",
                ]
            case .microphone:
                return [
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone",
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                ]
            }
        }
    }

    @discardableResult
    static func openSystemSettings(_ pane: Pane = .speech) -> Bool {
        for candidate in pane.urls {
            guard let url = URL(string: candidate) else { continue }
            if NSWorkspace.shared.open(url) { return true }
        }
        SpeechPermission.log("openSystemSettings: nothing opened for pane \(pane)")
        return false
    }

    static func openSystemSettings(for kind: Kind) {
        openSystemSettings(kind == .speech ? .speech : .microphone)
    }

    // MARK: - Guide

    /// Present the Chinese guidance window (never silently: a half-granted setup must
    /// be explainable).
    static func showGuide() {
        SpeechGuideWindowController.shared.showIfNeeded(force: true)
    }

    /// DiagnosticLog is main-actor isolated (module default), so this logger is too —
    /// every call site here already runs on the main actor.
    static func log(_ message: String) {
        DiagnosticLog.note("speech: permission " + message, file: "speech.log")
    }
}

/// Supplementary Chinese guidance window — one live status row per grant, so a
/// half-authorized machine is never a mystery.
@MainActor
final class SpeechGuideWindowController: NSWindowController {
    static let shared = SpeechGuideWindowController()

    private static let contentWidth: CGFloat = 460

    private var statusLabels: [SpeechPermission.Kind: NSTextField] = [:]
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    private let overallLabel = NSTextField(wrappingLabelWithString: "")
    private let requestButton = Theme.primaryButton("申请权限", symbol: "wand.and.stars")

    // DESIGNATED init, not `convenience`: this class overrides `init(coder:)`,
    // which stops Swift inheriting `NSWindowController.init(window:)`, so a
    // delegating `self.init(window:)` cannot resolve.
    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth + 40, height: 420),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "需要语音输入权限"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent()
        refreshStatus()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func showIfNeeded(force: Bool = false) {
        if !force && SpeechPermission.isGranted { return }
        // LSUIElement apps never auto-activate; bring ourselves forward explicitly.
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        refreshStatus()
    }

    // MARK: - Layout

    private func buildContent() {
        guard let window else { return }

        let title = NSTextField(labelWithString: "语音输入需要两项系统权限")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = NSStackView(views: [
            IconTileView(symbol: "mic.fill", side: 34, colors: [Theme.accentDeep, Theme.accent]),
            title,
        ])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10

        let explanation = Theme.hint(
            "• 「语音识别」：允许 JJType 把你说的话转成文字；\n"
            + "• 「麦克风」：允许 JJType 采集声音。\n\n"
            + "两项都授权后才能语音输入。状态为「未决定」时点「申请权限」，系统会弹出询问；"
            + "这两项授权即时生效，不需要重启 JJType（与「屏幕录制」不同）。")
        explanation.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        let card = Theme.card()
        card.content.addArrangedSubview(Theme.sectionHeader("权限状态"))
        for kind in SpeechPermission.Kind.allCases {
            card.content.addArrangedSubview(statusRow(for: kind))
        }

        warningLabel.font = Theme.caption()
        warningLabel.textColor = .systemRed
        warningLabel.maximumNumberOfLines = 0
        warningLabel.isHidden = true
        warningLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        overallLabel.font = Theme.body()
        overallLabel.textColor = .secondaryLabelColor
        overallLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        requestButton.target = self
        requestButton.action = #selector(requestPermissions)
        requestButton.keyEquivalent = "\r"
        let recheckButton = Theme.button("重新检测", symbol: "arrow.triangle.2.circlepath")
        recheckButton.target = self
        recheckButton.action = #selector(recheck)
        let doneButton = Theme.button("完成")
        doneButton.target = self
        doneButton.action = #selector(closeWindow)
        doneButton.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, doneButton, recheckButton, requestButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        let stack = NSStackView(views: [header, explanation, card, warningLabel, overallLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18),
            stack.widthAnchor.constraint(equalToConstant: Self.contentWidth),
        ])
        window.contentView = container
        window.setContentSize(container.fittingSize)
    }

    /// Purpose on the left, live status, and a jump to the pane that can fix it —
    /// needed because a refused grant has no in-app retry.
    private func statusRow(for kind: SpeechPermission.Kind) -> NSView {
        let name = NSTextField(labelWithString: "「\(kind.title)」")
        name.font = Theme.bodyMedium()
        let purpose = NSTextField(labelWithString: kind.purpose)
        purpose.font = Theme.caption()
        purpose.textColor = .secondaryLabelColor

        let status = NSTextField(labelWithString: "未检测")
        status.font = Theme.body()
        status.textColor = .secondaryLabelColor
        status.alignment = .right
        status.widthAnchor.constraint(equalToConstant: 120).isActive = true
        statusLabels[kind] = status

        let open = Theme.button("设置", symbol: "gearshape")
        open.target = self
        open.action = kind == .speech ? #selector(openSpeechPane) : #selector(openMicrophonePane)

        let names = NSStackView(views: [name, purpose])
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = 2
        names.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [names, status, open])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth - Theme.cardPadding * 2).isActive = true
        return row
    }

    // MARK: - Status

    private func refreshStatus() {
        let state = SpeechPermission.check()
        for kind in SpeechPermission.Kind.allCases {
            guard let label = statusLabels[kind] else { continue }
            let grant = state.grant(for: kind)
            label.stringValue = grant.label
            switch grant {
            case .authorized: label.textColor = .systemGreen
            case .notDetermined: label.textColor = .secondaryLabelColor
            case .denied, .restricted: label.textColor = .systemRed
            }
        }

        requestButton.isEnabled = !state.pendingKinds.isEmpty
        guard !state.isGranted else {
            overallLabel.stringValue = "✓ 两项权限均已就绪，可以直接使用语音输入。"
            overallLabel.textColor = .systemGreen
            warningLabel.isHidden = true
            return
        }

        overallLabel.textColor = .secondaryLabelColor
        warningLabel.isHidden = !state.hasBlocked
        if state.hasBlocked {
            let names = state.blockedKinds.map { "「\($0.title)」" }.joined(separator: "、")
            overallLabel.stringValue = "还缺少：\(names)，需要你手动打开。"
            warningLabel.stringValue =
                "\(names)此前已被拒绝：macOS 不会再弹出授权提示，应用内也无法重新申请。"
                + "请打开 系统设置 → 隐私与安全性 → 语音识别 / 麦克风，勾上 JJType，"
                + "然后点「重新检测」。"
        } else {
            let names = state.pendingKinds.map { "「\($0.title)」" }.joined(separator: "、")
            overallLabel.stringValue = "还缺少：\(names)，点「申请权限」由系统弹窗确认。"
        }
    }

    // MARK: - Actions

    @objc private func requestPermissions() {
        SpeechPermission.log("guide: 申请权限 clicked")
        SpeechPermission.request { [weak self] _ in
            self?.refreshStatus()
        }
    }

    @objc private func recheck() {
        refreshStatus()
    }

    @objc private func openSpeechPane() {
        SpeechPermission.openSystemSettings(.speech)
    }

    @objc private func openMicrophonePane() {
        SpeechPermission.openSystemSettings(.microphone)
    }

    @objc private func closeWindow() {
        window?.close()
    }
}
