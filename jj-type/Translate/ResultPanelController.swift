//
//  ResultPanelController.swift
//  jj-type
//
//  Non-activating floating result panel near the mouse: loading / error /
//  result states, corrected text on top + translation below, replace-via-⌘V,
//  copy, Esc & click-outside dismissal. The panel is created once and reused.
//

import AppKit
import Carbon.HIToolbox
import CoreGraphics

final class ResultPanelController: NSObject {
    private let panel: NSPanel
    private var onDismiss: (() -> Void)?

    private let stack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let errorLabel = NSTextField(labelWithString: "")
    private let correctedCaption = NSTextField(labelWithString: "纠正后")
    private let correctedLabel = NSTextField(wrappingLabelWithString: "")
    private let translationCaption = NSTextField(labelWithString: "翻译")
    private let translationLabel = NSTextField(wrappingLabelWithString: "")
    private let sourceTextLabel = NSTextField(wrappingLabelWithString: "")
    /// Result text lives in a capped viewport instead of a per-line limit: a
    /// long translation used to be clipped by `maximumNumberOfLines` mid-text
    /// with no way to read the rest ("最底下一行被挡住"). The label keeps its
    /// full height as the scroll view's document view.
    private let correctedScroll = NSScrollView()
    private let translationScroll = NSScrollView()
    private let sourceScroll = NSScrollView()
    private var correctedHeightConstraint: NSLayoutConstraint?
    private var translationHeightConstraint: NSLayoutConstraint?
    private var sourceHeightConstraint: NSLayoutConstraint?
    private static let maxBlockHeight: CGFloat = 240
    /// Source block cap: the original is context, not the answer — it scrolls
    /// past a few lines instead of shoving the result off the panel.
    private static let sourceMaxBlockHeight: CGFloat = 120
    private let replaceButton = Theme.primaryButton("替换原文")
    private let copyButton = Theme.button("复制")
    private let closeButton = Theme.button("关闭")
    /// AI quick-action chips (built-ins + custom), shown in the result state.
    private let actionsRow = NSStackView()
    /// Custom hover hints: this panel never becomes key, where the system
    /// help tag renders clipped — our own tooltip always shows the full text.
    private var persistentTooltipTargets: [ResultTooltipTarget] = []
    private var chipTooltipTargets: [ResultTooltipTarget] = []
    private weak var hoveredTooltipTarget: ResultTooltipTarget?
    private var tooltipPanel: NSPanel?
    private var tooltipLabel: NSTextField?
    private var tooltipTask: Task<Void, Never>?

    /// Source text of the last capture: displayed as the 原文 block, read by
    /// the speaker, and its IPA is shown when it is a single English word.
    /// Set by AppDelegate (cleared by `showLoading` before a new capture).
    var sourceText: String = "" {
        didSet {
            guard sourceText != oldValue else { return }
            sourceTextLabel.stringValue =
                sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            refreshSourceRow()
            applyStateVisibility()
            if panel.isVisible { refit() }
        }
    }
    /// Text the source block was last measured for — the source stays fixed
    /// while a reply streams, so refits never re-measure it.
    private var measuredSourceText = ""
    private let sourceSpeakButton = Theme.iconButton(symbol: "speaker.wave.2")
    private let sourceCaption = NSTextField(labelWithString: "原文")
    private let sourcePhoneticLabel = NSTextField(labelWithString: "")
    private let sourceRow = NSStackView()
    private var speechObserver: NSObjectProtocol?
    /// Text the current IPA label belongs to — speech-state notifications call
    /// `refreshSourceRow()` repeatedly and must not re-run the lookup.
    private var phoneticSourceText = ""

    /// Set by AppDelegate before each flow; clicking a chip fires this.
    var quickActions: [QuickAction] = []
    var onQuickAction: ((QuickAction) -> Void)?
    /// QR chip: generates a code for the captured source text (utils-5).
    var onGenerateQR: (() -> Void)?
    /// Follow-up question submitted (Enter or 发送). The panel has already
    /// appended the question and entered its busy state; AppDelegate answers
    /// via `showFollowUpPreview` / `showFollowUpAnswer` / `showFollowUpError`.
    var onFollowUp: ((String) -> Void)?
    /// Fired on every dismissal, so AppDelegate can cancel an in-flight
    /// follow-up request (the panel has no other teardown hook).
    var onDismissed: (() -> Void)?

    // Follow-up ("继续追问") section: a question field at the bottom of the
    // result state plus a transcript block showing every question/answer.
    private let followUpScroll = NSScrollView()
    private let followUpTranscriptLabel = NSTextField(wrappingLabelWithString: "")
    private var followUpHeightConstraint: NSLayoutConstraint?
    /// Transcript cap: past a few rounds the Q&A log scrolls instead of
    /// pushing the result off the top of the panel.
    private static let followUpMaxBlockHeight: CGFloat = 220
    private let followUpSpinner = NSProgressIndicator()
    private let followUpStatusLabel = NSTextField(labelWithString: "正在回答…")
    private let followUpLoadingRow = NSStackView()
    private let followUpErrorLabel = NSTextField(wrappingLabelWithString: "")
    private let followUpField = ResultFollowUpField()
    private let followUpSendButton = NSButton(title: "发送", target: nil, action: nil)
    private let followUpInputRow = NSStackView()
    private struct FollowUpRound {
        let question: String
        var answer: String
    }
    private var followUpRounds: [FollowUpRound] = []
    private var followUpBusy = false
    private var followUpPreviewWorkItem: DispatchWorkItem?
    private var lastFollowUpPreview = ""

    private var replaceText: String?
    private var globalMonitors: [Any] = []
    private var autoDismissWorkItem: DispatchWorkItem?

    private let panelWidth: CGFloat = 380

    override init() {
        panel = ResultPanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 120),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        super.init()
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear

        let background = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 120))
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12

        buildLayout(in: background)
        panel.contentView = background
        // Speaker glyph follows the shared speech state (a stop from another
        // surface must reset this panel too).
        speechObserver = NotificationCenter.default.addObserver(
            forName: .jjTypeSpeechStateChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSourceRow() }
            }
    }

    var isVisible: Bool { panel.isVisible }

    // MARK: - Public states

    func showLoading(near point: NSPoint, mode: TranslateMode, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        cancelAutoDismiss()
        // The capture runs after this call: never show the previous flow's
        // source while the new one is still being captured.
        sourceText = ""
        resetFollowUp()
        statusLabel.stringValue = mode == .translate ? "正在翻译…" : "正在纠正并翻译…"
        // Chips show DURING loading too (utils-3 follow-up): the actions are
        // visible the moment the panel appears, and clicking one cancels the
        // in-flight request and switches action (latest-wins in AppDelegate).
        rebuildQuickActionButtons()
        setState(.loading)
        present(near: point)
    }

    // MARK: - Streaming preview

    private var streamRefitWorkItem: DispatchWorkItem?
    private var lastStreamPreview = ""
    /// Preview repaints are throttled: a refit per token would re-layout the
    /// panel dozens of times a second (and the panel grows on every line).
    private static let streamRefitInterval: TimeInterval = 0.08

    /// Live preview while a request streams. Stays in the loading state (the
    /// spinner keeps turning) but shows the growing translation under it, so a
    /// long paragraph never looks frozen.
    func showStreamPreview(_ text: String) {
        lastStreamPreview = text
        guard streamRefitWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.streamRefitWorkItem = nil
            self.applyStreamPreview()
        }
        streamRefitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.streamRefitInterval, execute: work)
    }

    private func applyStreamPreview() {
        guard !lastStreamPreview.isEmpty else { return }
        // `setState` hides the translation block outside the result state, so
        // it must run BEFORE the preview is shown — the reverse order left the
        // streamed text invisible while the request was still running.
        setState(.loading)
        correctedLabel.stringValue = ""
        correctedCaption.isHidden = true
        correctedLabel.isHidden = true
        correctedScroll.isHidden = true
        translationCaption.stringValue = "翻译中…"
        translationLabel.stringValue = lastStreamPreview
        translationCaption.isHidden = false
        translationLabel.isHidden = false
        translationScroll.isHidden = false
        refit()
    }

    /// Drops any pending preview repaint (the final result replaces it).
    private func cancelStreamPreview() {
        streamRefitWorkItem?.cancel()
        streamRefitWorkItem = nil
        lastStreamPreview = ""
    }

    func showResult(_ result: GrammarResult, replaceEnabled: Bool) {
        cancelStreamPreview()
        resetFollowUp()
        // A copy click schedules an auto-dismiss; a late result (e.g. the
        // stream's final frame) must not be torn down by it.
        cancelAutoDismiss()
        let corrected = result.corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = result.translation.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Display gate: a "correction" identical to the source or to the
        // translation is noise (translate mode echoes the source when nothing
        // was misspelled) — only a genuine fix earns the extra row.
        let hasCorrected = !corrected.isEmpty && corrected != source && corrected != translation
        // A quick action may have re-titled the caption; restore the default.
        translationCaption.stringValue = "翻译"
        correctedLabel.stringValue = hasCorrected ? corrected : ""
        translationLabel.stringValue = result.translation
        // Replace keeps its original semantics: the corrected text when the
        // model produced one, the translation otherwise.
        replaceText = corrected.isEmpty ? result.translation : corrected
        replaceButton.isEnabled = replaceEnabled && !(replaceText ?? "").isEmpty
        correctedCaption.isHidden = !hasCorrected
        correctedLabel.isHidden = !hasCorrected
        correctedScroll.isHidden = !hasCorrected
        // Auto-copy (B3): the corrected text (or translation when no correction)
        // lands on the pasteboard immediately so the user can paste right away.
        if let text = replaceText, !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copyButton.title = "已复制"
        } else {
            copyButton.title = "复制"
        }
        setState(.result)
        rebuildQuickActionButtons()
        refreshSourceRow()
        refit()
    }

    /// Quick action in flight: same loading state, action-specific label.
    /// When triggered from the selection bar the panel is NOT on screen yet —
    /// it must present itself near the cursor or the action looks dead.
    func showQuickLoading(actionName: String, near point: NSPoint? = nil) {
        cancelAutoDismiss()
        resetFollowUp()
        statusLabel.stringValue = "正在\(actionName)…"
        rebuildQuickActionButtons()
        setState(.loading)
        if panel.isVisible {
            refit()
        } else {
            present(near: point ?? NSEvent.mouseLocation)
        }
    }

    /// Quick action result: single text block titled with the action name,
    /// same replace / copy affordances as the grammar result.
    func showQuickResult(title: String, text: String, replaceEnabled: Bool) {
        cancelStreamPreview()
        resetFollowUp()
        cancelAutoDismiss()
        correctedLabel.stringValue = ""
        translationCaption.stringValue = title
        translationLabel.stringValue = text
        replaceText = text
        replaceButton.isEnabled = replaceEnabled && !text.isEmpty
        if !text.isEmpty {
            // Auto-copy parity with showResult (B3): result ready to paste.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copyButton.title = "已复制"
        } else {
            copyButton.title = "复制"
        }
        setState(.result)
        rebuildQuickActionButtons()
        refreshSourceRow()
        refit()
    }

    // MARK: - Follow-ups ("继续追问")

    /// Streamed preview of the pending follow-up answer.
    func showFollowUpPreview(_ text: String) {
        guard followUpBusy else { return }
        lastFollowUpPreview = text
        guard followUpPreviewWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.followUpPreviewWorkItem = nil
            self.applyFollowUpPreview()
        }
        followUpPreviewWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.streamRefitInterval, execute: work)
    }

    private func applyFollowUpPreview() {
        guard followUpBusy, !followUpRounds.isEmpty else { return }
        followUpRounds[followUpRounds.count - 1].answer = lastFollowUpPreview
        refreshFollowUp()
        if panel.isVisible { refit(preserveMainScrolls: true) }
    }

    /// Final answer for the pending question.
    func showFollowUpAnswer(_ text: String) {
        cancelFollowUpPreview()
        guard followUpBusy, !followUpRounds.isEmpty else { return }
        followUpBusy = false
        followUpSendButton.isEnabled = true
        followUpRounds[followUpRounds.count - 1].answer = text
        refreshFollowUp()
        if panel.isVisible { refit(preserveMainScrolls: true) }
    }

    /// Follow-up failed: the pending question goes back into the field so it
    /// can be retried without retyping. This also drops any half-streamed
    /// preview text — it is not a finished answer and must not stay in the
    /// transcript as if it were one.
    func showFollowUpError(_ message: String) {
        cancelFollowUpPreview()
        // A late error from a superseded request (or after the answer already
        // landed) must not touch the transcript or panel state.
        guard followUpBusy else { return }
        followUpBusy = false
        followUpSendButton.isEnabled = true
        followUpErrorLabel.stringValue = message
        if let last = followUpRounds.last {
            followUpRounds.removeLast()
            if followUpField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                followUpField.stringValue = last.question
            }
        }
        refreshFollowUp()
        if panel.isVisible { refit(preserveMainScrolls: true) }
    }

    /// Fresh result context: drops the transcript, restores the field and
    /// cancels any half-streamed preview. Called whenever a main flow starts
    /// or replaces the result.
    private func resetFollowUp() {
        cancelFollowUpPreview()
        releaseKeyFocus()
        followUpRounds = []
        followUpBusy = false
        lastFollowUpPreview = ""
        followUpField.stringValue = ""
        followUpSendButton.isEnabled = true
        followUpErrorLabel.stringValue = ""
        refreshFollowUp()
    }

    /// Typing a follow-up keys this borderless panel (so the field can accept
    /// keystrokes). Ending that interaction must hand key status back — a
    /// hidden or superseded panel left keyed would keep eating keystrokes.
    private func releaseKeyFocus() {
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        panel.resignKey()
    }

    private func cancelFollowUpPreview() {
        followUpPreviewWorkItem?.cancel()
        followUpPreviewWorkItem = nil
        lastFollowUpPreview = ""
    }

    private func refreshFollowUp() {
        updateFollowUpTranscript()
        applyFollowUpVisibility()
        updateFollowUpBlock()
    }

    private func applyFollowUpVisibility() {
        let inResult = currentState == .result
        followUpScroll.isHidden = !(inResult && !followUpRounds.isEmpty)
        // Once tokens stream in, the growing answer itself is the progress
        // indicator; keeping the spinner row would make the panel shrink
        // by that row's height the moment the final answer lands.
        let hasAnswerText = followUpRounds.last.map {
            !$0.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false
        followUpLoadingRow.isHidden = !(inResult && followUpBusy && !hasAnswerText)
        followUpErrorLabel.isHidden =
            !(inResult && !followUpErrorLabel.stringValue.isEmpty)
        followUpInputRow.isHidden = !inResult
    }

    private func updateFollowUpTranscript() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = 6
        let prefixFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let questionFont = NSFont.systemFont(ofSize: 12, weight: .medium)
        let answerFont = NSFont.systemFont(ofSize: 13)
        let builder = NSMutableAttributedString()
        for (index, round) in followUpRounds.enumerated() {
            if index > 0 {
                builder.append(NSAttributedString(string: "\n", attributes: [
                    .font: answerFont, .paragraphStyle: paragraph,
                ]))
            }
            builder.append(NSAttributedString(string: "追问：", attributes: [
                .font: prefixFont,
                .foregroundColor: Theme.accent,
                .paragraphStyle: paragraph,
            ]))
            builder.append(NSAttributedString(string: round.question, attributes: [
                .font: questionFont,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]))
            if !round.answer.isEmpty {
                builder.append(NSAttributedString(string: "\n" + round.answer, attributes: [
                    .font: answerFont,
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: paragraph,
                ]))
            }
        }
        followUpTranscriptLabel.attributedStringValue = builder
    }

    @objc private func followUpSubmitted() {
        submitFollowUp()
    }

    @objc private func followUpSendClicked() {
        submitFollowUp()
    }

    private func submitFollowUp() {
        let question = followUpField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentState == .result, !question.isEmpty, !followUpBusy else { return }
        followUpField.stringValue = ""
        followUpErrorLabel.stringValue = ""
        followUpBusy = true
        followUpSendButton.isEnabled = false
        followUpRounds.append(FollowUpRound(question: question, answer: ""))
        refreshFollowUp()
        if panel.isVisible { refit(preserveMainScrolls: true) }
        onFollowUp?(question)
    }

    func showError(_ message: String) {
        cancelStreamPreview()
        cancelAutoDismiss()
        errorLabel.stringValue = message
        replaceText = nil
        setState(.error)
        // The panel must become visible when the error is the first thing to show
        // (e.g. the no-active-provider path runs before any showLoading).
        if panel.isVisible {
            refit()
        } else {
            present(near: NSEvent.mouseLocation)
        }
    }

    func dismiss() {
        cancelStreamPreview()
        cancelFollowUpPreview()
        cancelAutoDismiss()
        removeDismissMonitors()
        hideTooltip()
        releaseKeyFocus()
        // The panel is the only stop control — never leave a voice talking to
        // a dismissed panel.
        SpeechService.shared.stop()
        panel.orderOut(nil)
        onDismiss?()
        onDismiss = nil
        onDismissed?()
    }

    // MARK: - Layout & states

    private enum PanelState { case loading, error, result }

    private var currentState: PanelState = .loading

    private func buildLayout(in view: NSView) {
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)

        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.preferredMaxLayoutWidth = panelWidth - 48

        for caption in [correctedCaption, translationCaption] {
            caption.font = .systemFont(ofSize: 11, weight: .semibold)
            caption.textColor = Theme.accent
        }
        for label in [correctedLabel, translationLabel] {
            label.font = .systemFont(ofSize: 13)
            label.isSelectable = true
            label.lineBreakMode = .byWordWrapping
            label.preferredMaxLayoutWidth = panelWidth - 32
            // Unbounded: the scroll viewport below enforces the visual cap and
            // keeps everything past it reachable.
            label.maximumNumberOfLines = 0
            label.translatesAutoresizingMaskIntoConstraints = true
            label.autoresizingMask = []
        }
        sourceTextLabel.font = .systemFont(ofSize: 12)
        sourceTextLabel.textColor = .secondaryLabelColor
        sourceTextLabel.isSelectable = true
        sourceTextLabel.lineBreakMode = .byWordWrapping
        sourceTextLabel.preferredMaxLayoutWidth = panelWidth - 32
        sourceTextLabel.maximumNumberOfLines = 0
        sourceTextLabel.translatesAutoresizingMaskIntoConstraints = true
        sourceTextLabel.autoresizingMask = []
        sourceTextLabel.stringValue = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        followUpTranscriptLabel.font = .systemFont(ofSize: 13)
        // Not selectable: a selectable NSTextField hands itself to the shared
        // field editor on click, which flattens the attributed styling (accent
        // "追问：" prefix, question/answer type scale) and keys the panel.
        followUpTranscriptLabel.isSelectable = false
        followUpTranscriptLabel.lineBreakMode = .byWordWrapping
        followUpTranscriptLabel.preferredMaxLayoutWidth = panelWidth - 32
        followUpTranscriptLabel.maximumNumberOfLines = 0
        followUpTranscriptLabel.translatesAutoresizingMaskIntoConstraints = true
        followUpTranscriptLabel.autoresizingMask = []
        for (scroll, label) in [(sourceScroll, sourceTextLabel),
                                (correctedScroll, correctedLabel),
                                (translationScroll, translationLabel),
                                (followUpScroll, followUpTranscriptLabel)] {
            scroll.borderType = .noBorder
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.verticalScrollElasticity = .none
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.documentView = label
        }
        followUpScroll.isHidden = true

        followUpErrorLabel.font = .systemFont(ofSize: 12)
        followUpErrorLabel.textColor = .systemRed
        followUpErrorLabel.lineBreakMode = .byWordWrapping
        followUpErrorLabel.preferredMaxLayoutWidth = panelWidth - 32
        followUpErrorLabel.isHidden = true

        followUpSpinner.style = .spinning
        followUpSpinner.controlSize = .small
        followUpSpinner.startAnimation(nil)
        followUpStatusLabel.font = .systemFont(ofSize: 11)
        followUpStatusLabel.textColor = .secondaryLabelColor
        followUpLoadingRow.orientation = .horizontal
        followUpLoadingRow.alignment = .centerY
        followUpLoadingRow.spacing = 6
        followUpLoadingRow.addArrangedSubview(followUpSpinner)
        followUpLoadingRow.addArrangedSubview(followUpStatusLabel)
        followUpLoadingRow.isHidden = true

        followUpField.placeholderString = "继续追问…"
        followUpField.font = .systemFont(ofSize: 12)
        followUpField.controlSize = .small
        followUpField.isEditable = true
        followUpField.isSelectable = true
        followUpField.isBezeled = true
        followUpField.bezelStyle = .roundedBezel
        followUpField.drawsBackground = true
        followUpField.backgroundColor = .textBackgroundColor
        followUpField.usesSingleLineMode = true
        followUpField.target = self
        followUpField.action = #selector(followUpSubmitted)
        followUpField.cell?.sendsActionOnEndEditing = false
        followUpField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        followUpField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        followUpField.setAccessibilityLabel("继续追问")
        followUpSendButton.bezelStyle = .rounded
        followUpSendButton.controlSize = .small
        followUpSendButton.font = .systemFont(ofSize: 12)
        followUpSendButton.target = self
        followUpSendButton.action = #selector(followUpSendClicked)
        followUpSendButton.setContentHuggingPriority(.required, for: .horizontal)
        followUpSendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        addHoverTooltip(to: followUpSendButton) { "发送追问（回车）" }
        followUpInputRow.orientation = .horizontal
        followUpInputRow.alignment = .centerY
        followUpInputRow.spacing = 8
        followUpInputRow.distribution = .fill
        followUpInputRow.addArrangedSubview(followUpField)
        followUpInputRow.addArrangedSubview(followUpSendButton)
        followUpInputRow.isHidden = true

        configureActionButton(replaceButton, action: #selector(replaceClicked))
        configureActionButton(copyButton, action: #selector(copyClicked))
        configureActionButton(closeButton, action: #selector(closeClicked))
        addHoverTooltip(to: replaceButton) { [weak self] in
            guard let self else { return nil }
            return self.replaceButton.isEnabled ? "替换为当前结果" : "需要辅助功能权限才能替换原文"
        }
        addHoverTooltip(to: copyButton) { [weak self] in
            guard let self else { return nil }
            return self.copyButton.title == "已复制" ? "结果已复制到剪贴板" : "复制结果到剪贴板"
        }
        addHoverTooltip(to: closeButton) { "关闭（Esc）" }

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let loadingRow = NSStackView(views: [spinner, statusLabel])
        loadingRow.spacing = 8
        actionsRow.orientation = .horizontal
        actionsRow.spacing = 8
        let buttonsRow = NSStackView(views: [replaceButton, copyButton, closeButton])
        buttonsRow.spacing = 12

        // Source row: 原文 + speaker + IPA of the captured text (result only).
        sourceSpeakButton.target = self
        sourceSpeakButton.action = #selector(speakSourceClicked)
        sourceSpeakButton.setAccessibilityLabel("朗读原文")
        addHoverTooltip(to: sourceSpeakButton) { [weak self] in
            guard let self else { return nil }
            let text = self.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return SpeechService.shared.isSpeaking(text) ? "停止朗读" : "朗读原文"
        }
        sourceCaption.font = .systemFont(ofSize: 11, weight: .semibold)
        sourceCaption.textColor = Theme.accent
        sourcePhoneticLabel.font = .systemFont(ofSize: 11)
        sourcePhoneticLabel.textColor = .secondaryLabelColor
        sourcePhoneticLabel.lineBreakMode = .byTruncatingTail
        sourcePhoneticLabel.isHidden = true
        sourceRow.orientation = .horizontal
        sourceRow.alignment = .centerY
        sourceRow.spacing = 6
        sourceRow.addArrangedSubview(sourceCaption)
        sourceRow.addArrangedSubview(sourceSpeakButton)
        sourceRow.addArrangedSubview(sourcePhoneticLabel)
        sourceRow.isHidden = true
        // The panel width is fixed: a long IPA (a long word) must truncate,
        // never overflow the rounded edge.
        sourcePhoneticLabel.setContentCompressionResistancePriority(.defaultLow,
                                                                    for: .horizontal)
        sourceRow.widthAnchor.constraint(lessThanOrEqualToConstant: panelWidth - 32)
            .isActive = true

        let sourceBlockHeight = sourceScroll.heightAnchor.constraint(equalToConstant: 0)
        let blockHeight = correctedScroll.heightAnchor.constraint(equalToConstant: 0)
        let translationBlockHeight = translationScroll.heightAnchor.constraint(equalToConstant: 0)
        let followUpBlockHeight = followUpScroll.heightAnchor.constraint(equalToConstant: 0)
        sourceHeightConstraint = sourceBlockHeight
        correctedHeightConstraint = blockHeight
        translationHeightConstraint = translationBlockHeight
        followUpHeightConstraint = followUpBlockHeight
        NSLayoutConstraint.activate([
            sourceScroll.widthAnchor.constraint(equalToConstant: panelWidth - 32),
            correctedScroll.widthAnchor.constraint(equalToConstant: panelWidth - 32),
            translationScroll.widthAnchor.constraint(equalToConstant: panelWidth - 32),
            followUpScroll.widthAnchor.constraint(equalToConstant: panelWidth - 32),
            followUpInputRow.widthAnchor.constraint(equalToConstant: panelWidth - 32),
            sourceBlockHeight,
            blockHeight,
            translationBlockHeight,
            followUpBlockHeight,
        ])

        stack.addArrangedSubview(loadingRow)
        stack.addArrangedSubview(sourceRow)
        stack.addArrangedSubview(sourceScroll)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(correctedCaption)
        stack.addArrangedSubview(correctedScroll)
        stack.addArrangedSubview(translationCaption)
        stack.addArrangedSubview(translationScroll)
        stack.addArrangedSubview(followUpScroll)
        stack.addArrangedSubview(followUpLoadingRow)
        stack.addArrangedSubview(followUpErrorLabel)
        stack.addArrangedSubview(followUpInputRow)
        stack.addArrangedSubview(actionsRow)
        stack.addArrangedSubview(buttonsRow)
    }

    /// Rebuilds the quick-action chips from `quickActions` plus the trailing
    /// QR chip (always present — generation needs no AI provider). Called on
    /// every result state so edits in Settings apply to the next show.
    private func rebuildQuickActionButtons() {
        hideTooltip()
        chipTooltipTargets.forEach { $0.uninstall() }
        chipTooltipTargets.removeAll()
        actionsRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, action) in quickActions.enumerated() {
            let button = NSButton(title: action.name, target: self,
                                  action: #selector(quickActionClicked(_:)))
            button.tag = index
            button.bezelStyle = .rounded
            button.controlSize = .small
            actionsRow.addArrangedSubview(button)
            chipTooltipTargets.append(makeHoverTooltipTarget(for: button) { action.name })
        }
        let qrButton = NSButton(title: "二维码", target: self,
                                action: #selector(qrChipClicked))
        qrButton.bezelStyle = .rounded
        qrButton.controlSize = .small
        actionsRow.addArrangedSubview(qrButton)
        chipTooltipTargets.append(makeHoverTooltipTarget(for: qrButton) { "生成二维码" })
    }

    @objc private func quickActionClicked(_ sender: NSButton) {
        guard quickActions.indices.contains(sender.tag) else { return }
        onQuickAction?(quickActions[sender.tag])
    }

    @objc private func qrChipClicked() {
        onGenerateQR?()
    }

    private func configureActionButton(_ button: NSButton, action: Selector) {
        button.target = self
        button.action = action
    }

    private func setState(_ state: PanelState) {
        currentState = state
        applyStateVisibility()
    }

    /// Shows/hides each block for `currentState`. The source block follows
    /// only whether a captured source exists: it shows up as soon as the
    /// selection is captured (loading/streaming/result alike) so the user can
    /// read the original here instead of looking back at the covered selection.
    private func applyStateVisibility() {
        let state = currentState
        let hasSource = !sourceTextLabel.stringValue.isEmpty
        let loading = stack.arrangedSubviews.count > 0 ? stack.arrangedSubviews[0] : nil
        let buttons = stack.arrangedSubviews.last
        loading?.isHidden = state != .loading
        sourceRow.isHidden = !hasSource
        sourceScroll.isHidden = !hasSource
        errorLabel.isHidden = state != .error
        correctedCaption.isHidden = state != .result || correctedLabel.stringValue.isEmpty
        correctedLabel.isHidden = state != .result || correctedLabel.stringValue.isEmpty
        correctedScroll.isHidden = correctedLabel.isHidden
        translationCaption.isHidden = state != .result
        translationLabel.isHidden = state != .result
        translationScroll.isHidden = translationLabel.isHidden
        // Chips stay visible in loading AND result states (only errors hide
        // them) — the panel must show its action options immediately.
        actionsRow.isHidden = state == .error
        buttons?.isHidden = state == .loading
        applyFollowUpVisibility()
    }

    private func refit(preserveMainScrolls: Bool = false) {
        hideTooltip()
        updateResultBlocks()
        fitBlocksToScreen()
        panel.setContentSize(NSSize(width: panelWidth, height: stack.fittingSize.height))
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
        if !preserveMainScrolls {
            scrollMainBlocksToTop()
        }
        scrollFollowUpToBottom()
        // The origin stays fixed while the height grows: re-clamp vertically
        // so a tall result (arriving after the panel was positioned) never
        // crosses the top of the screen.
        if panel.isVisible,
           let visible = screenContaining(panel.frame.origin)?.visibleFrame {
            let ceiling = max(visible.minY + 12, visible.maxY - panel.frame.height - 8)
            var origin = panel.frame.origin
            origin.y = min(max(origin.y, visible.minY + 12), ceiling)
            if origin.y != panel.frame.origin.y {
                panel.setFrameOrigin(origin)
            }
        }
    }

    /// With 原文 + 纠正后 + 翻译 + 追问记录 all at their caps the stack can
    /// grow taller than the screen, pushing the top (原文) off-screen and
    /// letting the origin clamp park the panel half outside the visible frame.
    /// Shrink the scroll viewports (the labels keep their full document height,
    /// so the hidden text stays scrollable) until the panel fits.
    private func fitBlocksToScreen() {
        let screen = panel.screen ?? screenContaining(panel.frame.origin) ?? NSScreen.main
        let visibleHeight = screen?.visibleFrame.height ?? 900
        let maxHeight = max(200, visibleHeight - 20)
        var overflow = stack.fittingSize.height - maxHeight
        guard overflow > 0 else { return }
        // Shrink the newest / least-primary blocks first.
        let blocks: [(NSScrollView, NSLayoutConstraint?, CGFloat)] = [
            (followUpScroll, followUpHeightConstraint, 44),
            (translationScroll, translationHeightConstraint, 44),
            (correctedScroll, correctedHeightConstraint, 44),
            (sourceScroll, sourceHeightConstraint, 36),
        ]
        for (scroll, constraint, minimum) in blocks where !scroll.isHidden {
            guard overflow > 0, let constraint else { continue }
            let reducible = max(0, constraint.constant - minimum)
            let cut = min(overflow, reducible)
            constraint.constant -= cut
            overflow -= cut
        }
        // Pathological tiny screen: let viewports collapse completely rather
        // than leave the panel hanging off-screen.
        if overflow > 0 {
            for (scroll, constraint, _) in blocks where !scroll.isHidden {
                guard overflow > 0, let constraint else { continue }
                let cut = min(overflow, constraint.constant)
                constraint.constant -= cut
                overflow -= cut
            }
        }
    }

    /// Sizes each result block: the label (document view) gets its FULL text
    /// height so everything is scrollable, while the viewport is capped so a
    /// long translation never grows the panel off-screen.
    private func updateResultBlocks() {
        updateSourceBlock()
        updateFollowUpBlock()
        updateBlock(label: correctedLabel, constraint: correctedHeightConstraint)
        updateBlock(label: translationLabel, constraint: translationHeightConstraint)
    }

    private func updateFollowUpBlock() {
        let width = panelWidth - 32
        followUpTranscriptLabel.preferredMaxLayoutWidth = width
        let hasText = followUpTranscriptLabel.attributedStringValue.length > 0
        let contentHeight = hasText
            ? ceil(followUpTranscriptLabel.intrinsicContentSize.height) : 0
        followUpHeightConstraint?.constant = min(contentHeight, Self.followUpMaxBlockHeight)
        followUpTranscriptLabel.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
    }

    /// The source text stays fixed while a reply streams, so it is measured
    /// only when it changes instead of on every stream-preview refit.
    private func updateSourceBlock() {
        let width = panelWidth - 32
        let text = sourceTextLabel.stringValue
        guard text != measuredSourceText else { return }
        measuredSourceText = text
        sourceTextLabel.preferredMaxLayoutWidth = width
        let contentHeight = text.isEmpty
            ? 0 : ceil(sourceTextLabel.intrinsicContentSize.height)
        sourceHeightConstraint?.constant = min(contentHeight, Self.sourceMaxBlockHeight)
        sourceTextLabel.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
    }

    private func updateBlock(label: NSTextField, constraint: NSLayoutConstraint?) {
        let width = panelWidth - 32
        label.preferredMaxLayoutWidth = width
        let contentHeight = label.stringValue.isEmpty
            ? 0 : ceil(label.intrinsicContentSize.height)
        constraint?.constant = min(contentHeight, Self.maxBlockHeight)
        label.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
    }

    /// New content always reads from its first line (the labels are flipped,
    /// so zero is the top). Follow-up updates leave the main blocks where the
    /// user scrolled them and only keep the transcript pinned to its newest
    /// round.
    private func scrollMainBlocksToTop() {
        for scroll in [sourceScroll, correctedScroll, translationScroll] {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// The transcript is flipped (0 = top), so the newest round is at the
    /// bottom: scroll to `contentHeight - clipHeight`. Scrolling to the raw
    /// document height overshot the viewport and left the whole transcript
    /// blank. The scroll is clamped so the view stays at 0 while it fits.
    private func scrollFollowUpToBottom() {
        let clipHeight = followUpScroll.contentView.bounds.height
        let contentHeight = followUpTranscriptLabel.frame.height
        let bottom = max(0, contentHeight - clipHeight)
        followUpScroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        followUpScroll.reflectScrolledClipView(followUpScroll.contentView)
    }

    private func present(near point: NSPoint) {
        refit()
        positionPanel(near: point)
        removeDismissMonitors()
        installDismissMonitors()
        panel.orderFrontRegardless()
    }

    /// Right-and-below the selection by default; when there is not enough
    /// room below (text at the bottom of the screen) the panel flips ABOVE
    /// the selection — clamping to the screen bottom instead would cover the
    /// text and park the panel in the Dock's slide-in strip.
    private func positionPanel(near point: NSPoint) {
        let size = panel.frame.size
        var origin = NSPoint(x: point.x + 16, y: point.y - 16 - size.height)
        if let screen = screenContaining(point) {
            let visible = screen.visibleFrame
            // Bottom flip: the natural spot would fall off the screen → put
            // the panel above the selection instead.
            if origin.y < visible.minY + 12 {
                origin.y = point.y + 24
            }
            // Top guard: a tall panel flipped up must still fit; overlapping
            // the cursor is the acceptable fallback, off-screen is not.
            origin.y = min(max(origin.y, visible.minY + 12),
                           max(visible.minY + 12, visible.maxY - size.height - 8))
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        }
        panel.setFrameOrigin(origin)
    }

    private func screenContaining(_ point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    // MARK: - Dismiss monitors (Esc anywhere + click outside)

    private func installDismissMonitors() {
        let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleOutsideClick(event) }
        }
        let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleKeyEvent(event) }
        }
        let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleKeyEvent(event)
            }
            return event
        }
        // Local mouse monitor: clicks on our own windows (settings/guide/status menu)
        // are outside the panel and must dismiss it too — global monitors do not see them.
        let localMouse = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.hideTooltip()
                self?.handleOutsideClick(event)
            }
            return event
        }
        globalMonitors = [globalMouse, globalKey, localKey, localMouse].compactMap { $0 }
    }

    private func removeDismissMonitors() {
        globalMonitors.forEach { NSEvent.removeMonitor($0) }
        globalMonitors = []
    }

    private func handleOutsideClick(_ event: NSEvent) {
        let screenLocation = NSEvent.mouseLocation
        if !panel.frame.contains(screenLocation) { dismiss() }
    }

    private func handleKeyEvent(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) { dismiss() }
    }

    // MARK: - Source speaker & phonetics

    @objc private func speakSourceClicked() {
        SpeechService.shared.toggle(sourceText)
    }

    /// Speaker glyph + IPA label for the captured source text. The row keeps a
    /// constant height (the button is always there), so a late phonetic result
    /// never resizes the panel.
    private func refreshSourceRow() {
        let text = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let speech = SpeechService.shared
        sourceSpeakButton.isEnabled = !text.isEmpty
        Theme.setSymbol(speech.isSpeaking(text) ? "stop.fill" : "speaker.wave.2",
                        on: sourceSpeakButton)
        sourceSpeakButton.setAccessibilityLabel(speech.isSpeaking(text) ? "停止朗读" : "朗读原文")
        guard text != phoneticSourceText else { return }
        phoneticSourceText = text
        sourcePhoneticLabel.stringValue = ""
        sourcePhoneticLabel.isHidden = true
        guard PhoneticService.isSingleEnglishWord(text) else { return }
        PhoneticService.lookup(text) { [weak self] phonetic in
            guard let self, self.phoneticSourceText == text else { return }
            self.sourcePhoneticLabel.stringValue = phonetic ?? ""
            self.sourcePhoneticLabel.isHidden = (phonetic ?? "").isEmpty
        }
    }

    // MARK: - Actions

    @objc private func replaceClicked() {
        guard let text = replaceText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if panel.isKeyWindow {
            // A typed follow-up made this panel the key window: drop key
            // status FIRST and give the system a beat to restore the target
            // app's window, or the synthetic ⌘V would land in the panel.
            panel.orderOut(nil)
            panel.resignKey()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.postCommandV()
                self?.dismiss()
            }
            return
        }
        // Small delay so the target app regains paste readiness after panel interaction.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.postCommandV()
            self?.dismiss()
        }
    }

    @objc private func copyClicked() {
        if let text = replaceText, !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        copyButton.title = "已复制"
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        autoDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    @objc private func closeClicked() {
        dismiss()
    }

    private func cancelAutoDismiss() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
        copyButton.title = "复制"
    }

    /// Synthesizes ⌘V to the session event tap (needs Accessibility).
    private func postCommandV() {
        let keyCodeV: CGKeyCode = 9
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false)
        keyDown?.flags = CGEventFlags.maskCommand
        keyUp?.flags = CGEventFlags.maskCommand
        keyDown?.post(tap: .cgSessionEventTap)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    // MARK: - Hover hints

    private func addHoverTooltip(to button: NSButton, text: @escaping () -> String?) {
        persistentTooltipTargets.append(makeHoverTooltipTarget(for: button, text: text))
    }

    /// Explicit tooltips AND expansion tooltips are both system help tags: on
    /// this never-key panel they render clipped, so every button gets our own
    /// wrapping tooltip instead (and expansion hints are switched off).
    private func makeHoverTooltipTarget(for button: NSButton,
                                       text: @escaping () -> String?) -> ResultTooltipTarget {
        button.allowsExpansionToolTips = false
        let target = ResultTooltipTarget(view: button, textProvider: text)
        target.onEnter = { [weak self] target in self?.scheduleTooltip(for: target) }
        target.onExit = { [weak self] target in self?.dismissTooltip(for: target) }
        target.install()
        return target
    }

    private func scheduleTooltip(for target: ResultTooltipTarget) {
        if hoveredTooltipTarget !== target { tooltipPanel?.orderOut(nil) }
        hoveredTooltipTarget = target
        tooltipTask?.cancel()
        tooltipTask = Task { [weak self, weak target] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled, let self, let target,
                  self.hoveredTooltipTarget === target, self.panel.isVisible else { return }
            self.presentTooltip(for: target)
        }
    }

    private func dismissTooltip(for target: ResultTooltipTarget) {
        guard hoveredTooltipTarget === target else { return }
        hoveredTooltipTarget = nil
        hideTooltip()
    }

    private func hideTooltip() {
        tooltipTask?.cancel()
        tooltipTask = nil
        tooltipPanel?.orderOut(nil)
    }

    private func presentTooltip(for target: ResultTooltipTarget) {
        guard let view = target.view, let window = view.window else { return }
        guard let raw = target.textProvider()?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
        let panel = tooltipPanel ?? makeTooltipPanel()
        guard let label = tooltipLabel else { return }

        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let maxTextWidth: CGFloat = 280
        func measure(_ width: CGFloat) -> NSRect {
            (raw as NSString).boundingRect(
                with: NSSize(width: width, height: 10_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font],
                context: nil)
        }
        let textWidth = min(maxTextWidth, ceil(measure(maxTextWidth).width))
        let textHeight = ceil(measure(textWidth).height)
        let padH: CGFloat = 10
        let padV: CGFloat = 7
        let size = NSSize(width: max(40, textWidth + padH * 2),
                          height: max(24, textHeight + padV * 2))
        label.font = font
        label.stringValue = raw
        panel.setContentSize(size)
        panel.contentView?.frame = NSRect(origin: .zero, size: size)
        label.frame = NSRect(x: padH, y: padV, width: textWidth, height: textHeight)

        let onScreen = window.convertToScreen(view.convert(view.bounds, to: nil))
        let visible = window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? onScreen
        var x = onScreen.midX - size.width / 2
        var y = onScreen.maxY + 7
        if y + size.height > visible.maxY - 4 {
            y = onScreen.minY - 7 - size.height
        }
        y = max(y, visible.minY + 4)
        x = min(max(x, visible.minX + 8),
                max(visible.minX + 8, visible.maxX - size.width - 8))
        panel.setFrameOrigin(CGPoint(x: x, y: y))
        panel.orderFrontRegardless()
    }

    private func makeTooltipPanel() -> NSPanel {
        let created = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 28),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered,
                              defer: false)
        created.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isReleasedWhenClosed = false
        created.hidesOnDeactivate = false
        created.ignoresMouseEvents = true

        let effect = NSVisualEffectView(frame: .zero)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 6
        effect.layer?.masksToBounds = true
        created.contentView = effect

        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.isSelectable = false
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        effect.addSubview(label)
        tooltipLabel = label
        tooltipPanel = created
        return created
    }
}

/// Borderless panels cannot become key by default, and without key status the
/// follow-up field never receives keystrokes. `.nonactivatingPanel` still
/// applies: the panel takes keys without activating the app, so the selection's
/// app stays frontmost and paste-back keeps landing there.
private final class ResultPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Follow-up question field: a click must pull keyboard focus into this
/// non-activating panel (borderless panels do not do that on their own).
private final class ResultFollowUpField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }
}

/// Tracking-area owner for one button's hover hint. Kept alive by the panel
/// controller; the view reference stays weak so rebuilt chips never leak.
private final class ResultTooltipTarget: NSResponder {
    weak var view: NSView?
    let textProvider: () -> String?
    var onEnter: ((ResultTooltipTarget) -> Void)?
    var onExit: ((ResultTooltipTarget) -> Void)?
    private var tracking: NSTrackingArea?

    init(view: NSView, textProvider: @escaping () -> String?) {
        self.view = view
        self.textProvider = textProvider
        super.init()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func install() {
        guard let view else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        view.addTrackingArea(area)
        tracking = area
    }

    func uninstall() {
        if let tracking {
            view?.removeTrackingArea(tracking)
        }
        tracking = nil
    }

    override func mouseEntered(with event: NSEvent) {
        onEnter?(self)
    }

    override func mouseExited(with event: NSEvent) {
        onExit?(self)
    }
}
