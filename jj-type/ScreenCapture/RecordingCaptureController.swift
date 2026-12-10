//
//  RecordingCaptureController.swift
//  jj-type
//
//  One region-recording session: the capture overlay is gone, a red border
//  marks the region, a non-activating HUD shows the elapsed time and offers
//  导出 MP4 / 导出 GIF / GIF & MP4 / 取消, and ScreenRecorder writes MP4 in
//  the background.
//
//  The border and the HUD are our own windows, so the recorder's content
//  filter drops them from every frame.
//

import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// What the user keeps after a recording. `.gif` trashes the intermediate
/// MP4 once the GIF export succeeded; `.both` keeps the pair.
nonisolated enum RecordingExportMode: Sendable, Equatable {
    case mp4
    case gif
    case both
}

// MARK: - Controller

@MainActor
final class RecordingCaptureController {
    /// Final MP4 was written. `notify` is false during quit shutdown.
    var onFinish: ((URL, _ mode: RecordingExportMode, _ notify: Bool) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Non-fatal notice (e.g. the stream died and what was recorded so far was
    /// still saved).
    var onWarning: ((String) -> Void)?
    /// Recording actually started / ended — drives the menu title.
    var onStateChanged: (() -> Void)?

    private var recorder: ScreenRecorder?
    private var borderWindow: NSPanel?
    private var hud: RecordingHUDController?
    private var timer: Timer?
    private var startedAt = Date()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var isActive = false
    private var isEnding = false
    private var isShuttingDown = false
    private var selection: CGRect = .zero

    var isRunning: Bool { isActive }

    func start(displayID: CGDirectDisplayID,
               displayFrame: CGRect,
               selection: CGRect,
               configuration: RecordingConfiguration) {
        guard !isActive else { return }
        isActive = true
        isEnding = false
        self.selection = selection

        showBorder(selection)
        let hud = RecordingHUDController(anchor: selection)
        hud.onExport = { [weak self] mode in self?.requestExport(mode) }
        hud.onCancel = { [weak self] in self?.requestCancel() }
        hud.show()
        self.hud = hud
        installKeyMonitors()
        startedAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let controller = self else { return }
            Task { @MainActor in
                guard controller.isActive else { return }
                let elapsed = Int(Date().timeIntervalSince(controller.startedAt))
                controller.hud?.setElapsed(elapsed)
            }
        }
        hud.setElapsed(0)

        let outputURL = Self.outputURL(in: configuration.directory)
        // With 「录制 JJType 窗口」 on, everything the app draws is recorded
        // except this session's own border and HUD.
        let chromeWindowIDs = [borderWindow?.windowNumber ?? 0, hud.windowID]
            .filter { $0 > 0 }
            .map { CGWindowID($0) }
        Task { [weak self] in
            do {
                let recorder = try await ScreenRecorder.make(displayID: displayID,
                                                             displayFrame: displayFrame,
                                                             selection: selection,
                                                             options: configuration.options,
                                                             outputURL: outputURL,
                                                             excludingWindowIDs: chromeWindowIDs)
                guard let self, self.isActive, !self.isEnding else {
                    recorder.abort()
                    return
                }
                self.recorder = recorder
                recorder.onFailure = { [weak self] message in
                    guard let controller = self else { return }
                    Task { @MainActor in controller.handleRecorderFailure(message) }
                }
                try await recorder.start()
                self.onStateChanged?()
            } catch {
                guard let self else { return }
                self.finishWithStartError(error)
            }
        }
    }

    /// Silent teardown used when a new capture starts over an active session.
    func abort() {
        guard isActive else { return }
        isActive = false
        isEnding = true
        teardownChrome()
        let recorder = self.recorder
        self.recorder = nil
        onCancel = nil
        onError = nil
        onWarning = nil
        Task { _ = await recorder?.stop() }
    }

    /// Stop and keep the MP4 — the default for ⌥R / menu / quit paths.
    func requestFinish() {
        requestExport(.mp4)
    }

    func requestExport(_ mode: RecordingExportMode) {
        guard isActive, !isEnding else { return }
        isEnding = true
        hud?.beginSaving(mode: mode)
        Task { await finishRecording(keepFile: true, notify: true, mode: mode) }
    }

    func requestCancel() {
        guard isActive, !isEnding else { return }
        isEnding = true
        Task { await finishRecording(keepFile: false, notify: true) }
    }

    /// App is quitting: finalize the file within a bounded wait so a recording
    /// in progress is never left truncated. No UI callbacks — the process is
    /// going away.
    func shutdownForQuit() {
        guard isActive, !isShuttingDown else { return }
        isShuttingDown = true
        isEnding = true
        timer?.invalidate()
        timer = nil

        var finished = false
        Task { @MainActor in
            await self.finishRecording(keepFile: true, notify: false)
            finished = true
        }
        let deadline = Date().addingTimeInterval(4)
        while !finished && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        teardownChrome()
    }

    // MARK: - Finish

    private func finishRecording(keepFile: Bool,
                                 notify: Bool,
                                 mode: RecordingExportMode = .mp4) async {
        let recorder = self.recorder
        self.recorder = nil
        let result = await recorder?.stop()
        timer?.invalidate()
        timer = nil
        teardownChrome()
        isActive = false

        switch result {
        case .success(let url):
            if keepFile {
                onFinish?(url, mode, notify)
            } else {
                try? FileManager.default.removeItem(at: url)
                if notify { onCancel?() }
            }
        case .failure(let error):
            let message = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            if notify { onError?(message) }
        case .none:
            if notify { onCancel?() }
        }
        if notify { onStateChanged?() }
    }

    private func finishWithStartError(_ error: Error) {
        guard isActive else { return }
        isActive = false
        isEnding = true
        timer?.invalidate()
        timer = nil
        teardownChrome()
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        onError?(message)
        onStateChanged?()
    }

    private func handleRecorderFailure(_ message: String) {
        guard isActive, !isEnding else { return }
        // Keep whatever was recorded: the file is still useful, and a silent
        // drop would look like the app lost the session.
        onWarning?(message)
        requestFinish()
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
        // The border must never eat clicks meant for the recorded app.
        panel.ignoresMouseEvents = true
        panel.setFrame(frame, display: false)

        let view = RecordingBorderView(frame: NSRect(origin: .zero, size: frame.size))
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

    /// Esc cancels. The HUD's 取消 button is the always-available path.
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

    // MARK: - Naming

    private static func outputURL(in directory: URL) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        var url = directory.appendingPathComponent("JJType-Recording-\(stamp).mp4")
        var attempt = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("JJType-Recording-\(stamp)-\(attempt).mp4")
            attempt += 1
        }
        return url
    }
}

// MARK: - Border

@MainActor
final class RecordingBorderView: NSView {
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // White hairline outside the red line keeps the frame readable on
        // both dark and light content.
        NSColor.white.withAlphaComponent(0.65).setStroke()
        let outer = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        outer.lineWidth = 1
        outer.stroke()

        NSColor.systemRed.setStroke()
        let inner = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        inner.lineWidth = 2
        inner.stroke()
    }
}

// MARK: - HUD

@MainActor
final class RecordingHUDController {
    var onExport: ((RecordingExportMode) -> Void)?
    var onCancel: (() -> Void)?

    private let panel: NSPanel
    private let effect = NSVisualEffectView()
    private let stack = NSStackView()
    private let dot = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "录屏")
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let mp4Button = Theme.primaryButton("导出 MP4")
    private let gifButton = Theme.button("导出 GIF")
    private let bothButton = Theme.button("GIF & MP4")
    private let cancelButton = Theme.button("取消")
    private let anchor: CGRect

    init(anchor: CGRect) {
        self.anchor = anchor
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 110),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
    }

    /// The panel is excluded from the recording by window ID when the user
    /// chooses to record JJType's own windows.
    var windowID: Int { panel.windowNumber }

    func show() {
        build()
        statusLabel.stringValue = "正在录制选区；选择导出方式保存，Esc 取消"
        layoutPanel()
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
    }

    func setElapsed(_ seconds: Int) {
        let minutes = max(0, seconds) / 60
        let remainder = max(0, seconds) % 60
        timerLabel.stringValue = String(format: "%02d:%02d", minutes, remainder)
    }

    func beginSaving(mode: RecordingExportMode) {
        titleLabel.stringValue = "正在保存…"
        switch mode {
        case .mp4:
            statusLabel.stringValue = "请稍候，正在写入视频文件"
        case .gif, .both:
            statusLabel.stringValue = "请稍候，正在写入视频并导出 GIF"
        }
        mp4Button.isEnabled = false
        gifButton.isEnabled = false
        bothButton.isEnabled = false
        cancelButton.isEnabled = false
        dot.isHidden = true
        timerLabel.textColor = .secondaryLabelColor
        layoutPanel()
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

        dot.image = NSImage(systemSymbolName: "record.circle.fill",
                            accessibilityDescription: "录制中")
        dot.contentTintColor = .systemRed
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 16),
            dot.heightAnchor.constraint(equalToConstant: 16),
        ])

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        timerLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timerLabel.textColor = .systemRed

        let titleRow = NSStackView(views: [dot, titleLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6

        let headerRow = NSStackView(views: [titleRow, timerLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.preferredMaxLayoutWidth = 310

        mp4Button.target = self
        mp4Button.action = #selector(mp4Clicked)
        gifButton.target = self
        gifButton.action = #selector(gifClicked)
        bothButton.target = self
        bothButton.action = #selector(bothClicked)
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        let buttonRow = NSStackView(views: [cancelButton, gifButton, bothButton, mp4Button])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.alignment = .centerY

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(headerRow)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(buttonRow)
        stack.setCustomSpacing(6, after: headerRow)
        stack.setCustomSpacing(10, after: statusLabel)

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
        var size = stack.fittingSize
        // NSStackView under-measures the trailing inset for the widest row
        // (the button row was laid out flush to the panel's right edge), so
        // size from the rows' own fitting widths plus both insets.
        let insets = stack.edgeInsets
        let rowWidth = stack.arrangedSubviews.map { $0.fittingSize.width }.max() ?? 0
        size.width = max(size.width, rowWidth + insets.left + insets.right)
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

    @objc private func mp4Clicked() {
        onExport?(.mp4)
    }

    @objc private func gifClicked() {
        onExport?(.gif)
    }

    @objc private func bothClicked() {
        onExport?(.both)
    }

    @objc private func cancelClicked() {
        onCancel?()
    }
}
