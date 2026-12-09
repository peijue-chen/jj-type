//
//  ScrollingCaptureController.swift
//  jj-type
//
//  One scrolling-screenshot session (manual scrolling): the capture overlay is
//  gone, a click-through accent border marks the region, a non-activating HUD
//  offers 完成 / 取消, and a background loop samples the region ~6×/s while the
//  user scrolls the app underneath. New content is stitched incrementally by
//  ScrollStitcher; 完成 composes one long image.
//
//  Manual scrolling needs no event synthesis and works in every app (browsers,
//  PDFs, tables) — the same approach as CleanShot X / Shottr.
//

import AppKit
import Carbon.HIToolbox
import CoreGraphics

// MARK: - Session plumbing

/// Cross-isolation command channel: the MainActor controller writes, the
/// nonisolated capture loop reads once per tick.
actor ScrollSessionControl {
    enum Command: Sendable {
        case finish
        case cancel
    }

    private var pending: Command?

    func request(_ command: Command) {
        pending = command
    }

    func take() -> Command? {
        defer { pending = nil }
        return pending
    }
}

nonisolated enum ScrollSessionEvent: Sendable {
    case progress(pixelHeight: Int, nearLimit: Bool)
    case warning(String)
}

nonisolated enum ScrollSessionResult: @unchecked Sendable {
    /// `trace` carries the stitcher's per-tick decision log; the controller
    /// writes it to scroll.log so a bad seam can be traced after the fact.
    case finished(CGImage, pixelHeight: Int, hitLimit: Bool, trace: [String])
    case cancelled
    case failed(String)
}

nonisolated enum ScrollSessionRunner {
    /// Runs until the user finishes/cancels, the stitched image reaches the
    /// length cap, or captures keep failing. Everything below the first await
    /// runs off the main actor.
    static func run(displayID: CGDirectDisplayID,
                    displayFrame: CGRect,
                    selection: CGRect,
                    control: ScrollSessionControl,
                    onEvent: @escaping @Sendable (ScrollSessionEvent) -> Void) async -> ScrollSessionResult {
        let source: ScrollFrameSource
        do {
            source = try await ScrollFrameSource.make(displayID: displayID,
                                                      displayFrame: displayFrame,
                                                      selection: selection)
        } catch {
            return .failed(message(for: error))
        }

        var stitcher: ScrollStitcher?
        var consecutiveErrors = 0
        var idleTicks = 0
        var warnedGap = false
        var warnedNearLimit = false

        while true {
            if let command = await control.take() {
                switch command {
                case .cancel:
                    return .cancelled
                case .finish:
                    guard let stitcher, let image = stitcher.compose() else {
                        return .failed("没有捕获到可用的内容")
                    }
                    return finishedResult(image, stitcher: stitcher, hitLimit: stitcher.reachedLimit)
                }
            }

            do {
                let frame = try await source.capture()
                consecutiveErrors = 0

                if stitcher == nil {
                    let scale = selection.width > 0
                        ? CGFloat(frame.width) / selection.width
                        : source.scale
                    stitcher = ScrollStitcher(pixelWidth: frame.width,
                                              frameHeight: frame.height,
                                              pointScale: scale)
                }

                if let stitcher,
                   frame.width == stitcher.pixelWidth,
                   frame.height == stitcher.frameHeight {
                    let update = stitcher.append(frame)
                    switch update {
                    case .firstFrame, .appended, .gap:
                        idleTicks = 0
                        if case .gap = update, !warnedGap {
                            warnedGap = true
                            onEvent(.warning("滚动过快，长图可能有内容缺失，请慢一些滚动"))
                        }
                        let nearLimit = stitcher.maxTotalPixelHeight - stitcher.totalPixelHeight < 2_000
                        if nearLimit, !warnedNearLimit {
                            warnedNearLimit = true
                            onEvent(.warning("接近最大长度，继续滚动会自动截断长图"))
                        }
                        onEvent(.progress(pixelHeight: stitcher.totalPixelHeight, nearLimit: nearLimit))
                    case .limitReached:
                        if let image = stitcher.compose() {
                            return finishedResult(image, stitcher: stitcher, hitLimit: true)
                        }
                        return .failed("生成长图失败")
                    case .unchanged, .scrolledBack:
                        idleTicks += 1
                    }
                }
            } catch {
                consecutiveErrors += 1
                // Screen locks / display reconfigurations can fail a few ticks
                // in a row; only a sustained run is fatal — and the frames
                // captured so far are still worth delivering.
                if consecutiveErrors >= 6 {
                    if let stitcher, let image = stitcher.compose() {
                        return finishedResult(image, stitcher: stitcher, hitLimit: false)
                    }
                    return .failed(message(for: error))
                }
            }

            let interval: UInt64 = idleTicks >= 5 ? 280_000_000 : 170_000_000
            try? await Task.sleep(nanoseconds: interval)
        }
    }

    private static func finishedResult(_ image: CGImage,
                                       stitcher: ScrollStitcher,
                                       hitLimit: Bool) -> ScrollSessionResult {
        var trace = stitcher.decisionTrace
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        trace.insert("session v\(version)(\(build)) w=\(stitcher.pixelWidth) h=\(stitcher.frameHeight) "
                     + "cap=\(stitcher.maxTotalPixelHeight) total=\(stitcher.totalPixelHeight) "
                     + "gap=\(stitcher.sawGap) limit=\(stitcher.reachedLimit)",
                     at: 0)
        return .finished(image,
                         pixelHeight: stitcher.totalPixelHeight,
                         hitLimit: hitLimit,
                         trace: trace)
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

// MARK: - Controller

@MainActor
final class ScrollingCaptureController {
    /// `pointSize` is the on-screen size of the composed image (the pasteboard
    /// copy uses it so a long shot pastes at the width the user selected).
    var onFinish: ((CGImage, CGSize) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((String) -> Void)?

    private let control = ScrollSessionControl()
    private var sessionTask: Task<Void, Never>?
    private var borderWindow: NSPanel?
    private var hud: ScrollHUDController?
    private var selection: CGRect = .zero
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var isActive = false
    private var isEnding = false

    var isRunning: Bool { isActive }

    func start(displayID: CGDirectDisplayID, displayFrame: CGRect, selection: CGRect) {
        guard !isActive else { return }
        isActive = true
        isEnding = false
        self.selection = selection

        showBorder(selection)
        let hud = ScrollHUDController(anchor: selection)
        hud.onFinish = { [weak self] in self?.requestFinish() }
        hud.onCancel = { [weak self] in self?.requestCancel() }
        hud.show()
        self.hud = hud
        installKeyMonitors()

        sessionTask = Task { [weak self, control] in
            let events: @Sendable (ScrollSessionEvent) -> Void = { [weak self] event in
                guard let self else { return }
                Task { @MainActor in self.handle(event) }
            }
            let result = await ScrollSessionRunner.run(displayID: displayID,
                                                       displayFrame: displayFrame,
                                                       selection: selection,
                                                       control: control,
                                                       onEvent: events)
            self?.sessionDidEnd(result)
        }
    }

    /// Silent teardown used when a new capture starts over an active session.
    func abort() {
        guard isActive else { return }
        isActive = false
        isEnding = true
        teardownChrome()
        sessionTask?.cancel()
        sessionTask = nil
        Task { await control.request(.cancel) }
    }

    func requestFinish() {
        guard isActive, !isEnding else { return }
        isEnding = true
        hud?.beginComposing()
        Task { await control.request(.finish) }
    }

    func requestCancel() {
        guard isActive, !isEnding else { return }
        isEnding = true
        Task { await control.request(.cancel) }
    }

    // MARK: - Events

    private func handle(_ event: ScrollSessionEvent) {
        guard isActive else { return }
        switch event {
        case .progress(let pixelHeight, _):
            hud?.setPixelHeight(pixelHeight)
        case .warning(let text):
            hud?.setWarning(text)
        }
    }

    private func sessionDidEnd(_ result: ScrollSessionResult) {
        guard isActive else { return }
        isActive = false
        sessionTask = nil
        teardownChrome()

        switch result {
        case .finished(let image, _, _, let trace):
            writeTrace(trace)
            let scale = selection.width > 0 ? CGFloat(image.width) / selection.width : 1
            let pointSize = CGSize(width: selection.width,
                                   height: max(1, CGFloat(image.height) / max(0.1, scale)))
            onFinish?(image, pointSize)
        case .cancelled:
            onCancel?()
        case .failed(let message):
            onError?(message)
        }
    }

    /// One write per session into its own rotated log. Invisible to the user
    /// unless they report a seam artifact — then the exact sticky bands,
    /// shifts and seam cuts of that session are on disk.
    private func writeTrace(_ trace: [String]) {
        guard trace.count > 1 else { return }
        DiagnosticLog.note(trace.joined(separator: "\n"), file: "scroll.log")
    }

    // MARK: - Chrome

    private func showBorder(_ selection: CGRect) {
        let frame = selection.integral
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // The border must never eat the scroll gestures it exists to observe.
        panel.ignoresMouseEvents = true
        panel.setFrame(frame, display: false)

        let view = ScrollBorderView(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = view
        panel.orderFrontRegardless()
        borderWindow = panel
    }

    private func teardownChrome() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        hud?.close()
        hud = nil
        borderWindow?.orderOut(nil)
        borderWindow = nil
    }

    /// Esc cancels. Global monitors need the Accessibility grant; the HUD's
    /// 取消 button is the always-available path (and never intercepts Return,
    /// which would steal keystrokes from the scrolled app).
    private func installKeyMonitors() {
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return }
            Task { @MainActor in self?.requestCancel() }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            self?.requestCancel()
            return nil
        }
    }
}

// MARK: - Border

@MainActor
final class ScrollBorderView: NSView {
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // White hairline outside the accent line keeps the frame readable on
        // both dark and light content.
        NSColor.white.withAlphaComponent(0.65).setStroke()
        let outer = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        outer.lineWidth = 1
        outer.stroke()

        Theme.accent.setStroke()
        let inner = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        inner.lineWidth = 2
        inner.stroke()
    }
}

// MARK: - HUD

@MainActor
final class ScrollHUDController {
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?

    private let panel: NSPanel
    private let effect = NSVisualEffectView()
    private let stack = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "滚动截图")
    private let progressLabel = NSTextField(labelWithString: "已拼接高度 0 像素")
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    private let finishButton = Theme.primaryButton("完成")
    private let cancelButton = Theme.button("取消")
    private let anchor: CGRect

    init(anchor: CGRect) {
        self.anchor = anchor
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
    }

    func show() {
        build()
        layoutPanel()
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
    }

    func setPixelHeight(_ pixelHeight: Int) {
        progressLabel.stringValue = "已拼接高度 \(pixelHeight) 像素"
    }

    func setWarning(_ text: String) {
        warningLabel.stringValue = text
        warningLabel.isHidden = false
        layoutPanel()
    }

    /// 完成 was pressed: composition can take a moment on long captures.
    func beginComposing() {
        titleLabel.stringValue = "正在生成长图…"
        progressLabel.stringValue = "请稍候，正在合成拼接结果"
        warningLabel.isHidden = true
        finishButton.isEnabled = false
        cancelButton.isEnabled = false
    }

    private func build() {
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false

        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "scroll", accessibilityDescription: nil)
        icon.contentTintColor = Theme.accent
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
        ])

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        progressLabel.textColor = Theme.accent

        let titleRow = NSStackView(views: [icon, titleLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        let hint = NSTextField(wrappingLabelWithString:
            "在选区中滚动页面内容，JJType 会自动拼接成长图；完成后点「完成」，Esc 取消")
        hint.font = Theme.caption()
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 330

        warningLabel.font = Theme.caption()
        warningLabel.textColor = .systemOrange
        warningLabel.preferredMaxLayoutWidth = 330
        warningLabel.isHidden = true

        finishButton.target = self
        finishButton.action = #selector(finishClicked)
        finishButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        let buttonRow = NSStackView(views: [cancelButton, finishButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.alignment = .centerY

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(titleRow)
        stack.addArrangedSubview(hint)
        stack.addArrangedSubview(progressLabel)
        stack.addArrangedSubview(warningLabel)
        stack.addArrangedSubview(buttonRow)
        stack.setCustomSpacing(6, after: titleRow)
        stack.setCustomSpacing(10, after: hint)

        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
    }

    private func layoutPanel() {
        stack.needsLayout = true
        stack.layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        panel.setContentSize(size)
        effect.frame = NSRect(origin: .zero, size: size)
        effect.layoutSubtreeIfNeeded()

        let visible = Self.screen(for: anchor)?.visibleFrame ?? anchor
        var x = anchor.midX - size.width / 2
        var y = anchor.minY - 10 - size.height
        if y < visible.minY + 8 {
            y = anchor.maxY + 10
        }
        x = min(max(x, visible.minX + 8), max(visible.minX + 8, visible.maxX - size.width - 8))
        y = min(max(y, visible.minY + 8), max(visible.minY + 8, visible.maxY - size.height - 8))
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    private static func screen(for anchor: CGRect) -> NSScreen? {
        let center = CGPoint(x: anchor.midX, y: anchor.midY)
        if let containing = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return containing
        }
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(anchor)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.screen ?? NSScreen.main
    }

    @objc private func finishClicked() {
        onFinish?()
    }

    @objc private func cancelClicked() {
        onCancel?()
    }
}
