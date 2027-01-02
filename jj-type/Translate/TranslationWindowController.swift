//
//  TranslationWindowController.swift
//  jj-type
//
//  Input-window mode for the translate hotkey (⌥+D, Bob/Easydict-style):
//  captured selection is pre-filled (with a visible source note) and translated
//  immediately; with no selection the window opens focused on the RETAINED
//  previous input/result for re-reading or retyping. Reused, never re-created.
//  Esc / ⌘W / ⌘Q dismiss — clicking another app does NOT close it (the window
//  is a normal window the user can leave open while working elsewhere).
//

import AppKit

/// Persists the last translation (It11 #2): survives window closes AND app
/// restarts via UserDefaults.
private enum LastTranslation {
    static let inputKey = "jjtype.lastTranslation.input"
    static let resultKey = "jjtype.lastTranslation.result"

    static func save(input: String, result: String) {
        UserDefaults.standard.set(input, forKey: inputKey)
        UserDefaults.standard.set(result, forKey: resultKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: inputKey)
        UserDefaults.standard.removeObject(forKey: resultKey)
    }

    static func load() -> (input: String, result: String)? {
        let defaults = UserDefaults.standard
        guard let input = defaults.string(forKey: inputKey),
              let result = defaults.string(forKey: resultKey),
              !input.isEmpty || !result.isEmpty else { return nil }
        return (input, result)
    }
}

final class TranslationWindowController: NSWindowController {
    var onTranslate: ((String) -> Void)?
    /// QR generation for the typed input (utils-5).
    var onGenerateQR: ((String) -> Void)?
    /// Translation history popover (owned by AppDelegate).
    var onShowHistory: (() -> Void)?
    /// A successful translation, reported once per request for the history
    /// store. Fired by `showResult`, which is the single success funnel.
    var onTranslated: ((_ input: String, _ output: String) -> Void)?

    /// Explicit frame persistence (It13 fix-2): NSWindow autosave alone is
    /// clobbered on the recreate path (contentViewController assignment resizes
    /// the window after the restore) and may be lost on SIGTERM kills — our own
    /// key with immediate synchronize() wins on both counts.
    private static let frameKey = "jjtype.translationWindowFrame"

    private let inputTextView = TranslationInputTextView()
    private let translateButton = Theme.primaryButton("翻译", symbol: "globe")
    private let clearButton = Theme.button("清空", symbol: "trash")
    private let qrButton = Theme.button("二维码", symbol: "qrcode")
    private let historyButton = Theme.button("历史", symbol: "clock.arrow.circlepath")
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let resultTextView = NSTextView()
    private var presenter: TranslationContentView?

    /// Speaker buttons (input / translation) and the IPA label of the input —
    /// shown only when the input is a single English word.
    private let speakInputButton = Theme.iconButton(symbol: "speaker.wave.2", toolTip: "朗读输入")
    private let speakResultButton = Theme.iconButton(symbol: "speaker.wave.2", toolTip: "朗读译文")
    /// Dictation (⌥⇧T or the header mic) — the transcript lands in the input box.
    private let micButton = Theme.iconButton(symbol: "mic", toolTip: "语音输入")
    /// What the box held when dictation began: a transcript is appended after it,
    /// so dictating over a half-written sentence never deletes the start.
    private var voiceBase = ""
    /// Set only for the hotkey path — a hands-free session translates itself when
    /// the transcript lands, a manual click on the mic leaves the text for review.
    private var voiceAutoTranslate = false
    private let inputPhoneticLabel = NSTextField(labelWithString: "")
    private var phoneticWorkItem: DispatchWorkItem?
    private var speechObserver: NSObjectProtocol?

    /// Spelling-correction row in the input card: shown only when the AI repaired
    /// typos in the English source. Deliberately non-destructive — the original
    /// stays in the input box until the user taps 应用.
    private let correctedRow = NSStackView()
    private let correctedCaption = NSTextField(labelWithString: "拼写已纠正")
    private let correctedLabel = NSTextField(wrappingLabelWithString: "")
    private let applyCorrectedButton = NSButton(title: "应用", target: nil, action: nil)
    /// Height the correction row currently adds to the window (0 while hidden).
    /// The window grows/shrinks by exactly this much, so a row appearing after
    /// the frame was set never squeezes the result area.
    private var correctedRowHeight: CGFloat = 0
    /// Text the in-flight request was started for. `showResult` compares the
    /// correction against THIS rather than the live input box — the user may
    /// keep typing while the request runs.
    private var lastTranslatedText = ""

    /// Character count of the captured selection currently pre-filled (nil when
    /// the user typed the text) — shown so the capture source stays visible.
    private var prefillCount: Int?
    private var statusFadeWorkItem: DispatchWorkItem?

    convenience init() {
        let content = TranslationContentView(frame: NSRect(x: 0, y: 0, width: 420, height: 380))
        let window = NSWindow(contentRect: content.bounds,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 翻译"
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        self.init(window: window)
        // Assign the content view controller FIRST — it resizes the window to the
        // content fitting size, which is exactly what clobbered the restored frame
        // on the recreate path (It13 fix-2 root cause). Only afterwards do we
        // restore the persisted frame, so no later sizing can override it.
        window.contentViewController = NSViewController()
        window.contentViewController?.view = content
        content.controller = self
        presenter = content
        buildLayout(in: content)
        refreshMicButton()
        inputTextView.delegate = self
        // Speaker glyphs follow the shared speech state (a stop from another
        // surface must not leave this window showing "speaking").
        speechObserver = NotificationCenter.default.addObserver(
            forName: .jjTypeSpeechStateChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSpeakButtons() }
            }

        // Explicit restore from our own key (wins over autosave).
        let savedRect = UserDefaults.standard.string(forKey: Self.frameKey)
            .map(NSRectFromString) ?? .zero
        if savedRect.width > 50, savedRect.height > 50 {
            window.setFrame(savedRect, display: false)
        } else {
            window.center()
        }
        // Belt-and-braces native autosave stays enabled.
        window.setFrameAutosaveName("jjtype.translationWindow")
        Self.clampFrameToVisibleScreen(window)

        restoreLastTranslation()
        // Persist the frame on every move/resize (rare events; immediate flush).
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveFrame() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveFrame() }
        }
        // The titlebar close button bypasses dismissWindow — observe willClose
        // so the status fade and speech state never leak past a closed window.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.statusFadeWorkItem?.cancel()
                self?.statusFadeWorkItem = nil
                self?.saveFrame()
                // The window is the only stop control — never leave a voice
                // talking to a closed window. cancel() also abandons a pending
                // permission request so it can't start a session after closing.
                SpeechService.shared.stop()
                SpeechInputService.shared.cancel()
            }
        }
    }

    // MARK: - Public API

    /// Shows the window WITHOUT activating — used while selection capture is
    /// still in flight so the original app keeps focus.
    func presentWithoutActivating() {
        prefillCount = nil
        setStatus("", color: .secondaryLabelColor, fades: false)
        setSpinner(false)
        window?.orderFrontRegardless()
    }

    /// No-selection path (It10 #4): bring to front and focus the input for
    /// typing while RETAINING the previous input + result for re-reading.
    /// The caret is placed at the end; typing naturally replaces.
    func activateAndFocusInput() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(inputTextView)
        let end = (inputTextView.string as NSString).length
        inputTextView.setSelectedRange(NSRange(location: end, length: 0))
    }

    /// Pre-fills the captured text and translates immediately (overwrites).
    func prefillAndTranslate(_ text: String) {
        inputTextView.string = text
        prefillCount = text.count
        window?.orderFrontRegardless()
        // Programmatic writes bypass the text-view delegate.
        updateInputPhonetic(debounced: false)
        refreshSpeakButtons()
        translateClicked()
    }

    /// Loading state: spinner on/off. Deliberately does NOT touch the status
    /// label or the fade timer — deferred "stop loading" calls after a result
    /// must not cancel a freshly scheduled hint fade (It10 #1 root cause).
    func setLoading(_ loading: Bool) {
        setSpinner(loading)
        if loading {
            if let prefillCount {
                setStatus("已获取选中文本（\(prefillCount) 字），正在翻译…",
                          color: .secondaryLabelColor, fades: false)
            } else {
                setStatus("正在翻译…", color: .secondaryLabelColor, fades: false)
            }
        }
    }

    /// Renders the translation. `corrected` is the spelling-repaired English
    /// source the model returned for an English input (empty when nothing was
    /// fixed) — surfaced as a non-destructive note under the input.
    func showResult(_ translation: String, corrected: String = "") {
        cancelStreamPreview()
        resultTextView.string = translation
        refreshSpeakButtons()
        setSpinner(false)
        if let prefillCount {
            setStatus("已获取选中文本（\(prefillCount) 字）· 已自动复制",
                      color: .secondaryLabelColor, fades: true)
        } else {
            setStatus("已自动复制，可直接粘贴", color: .secondaryLabelColor, fades: true)
        }
        // Auto-copy: the translation lands on the pasteboard immediately.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(translation, forType: .string)
        // Persist the last translation (It11 #2) — survives closes and restarts.
        LastTranslation.save(input: inputTextView.string, result: translation)
        setCorrectedText(corrected)
        // History entry (input / output / provider), searchable in the popover.
        onTranslated?(lastTranslatedText.isEmpty ? inputTextView.string : lastTranslatedText,
                      translation)
    }

    func showError(_ message: String) {
        cancelStreamPreview()
        setSpinner(false)
        refreshSpeakButtons()
        setStatus(message, color: .systemRed, fades: true)
    }

    // MARK: - Streaming preview

    private var streamRefitWorkItem: DispatchWorkItem?
    private var lastStreamPreview = ""
    /// 80 ms throttle: the result area must not re-layout on every token.
    private static let streamRefitInterval: TimeInterval = 0.08

    /// Live preview of the streaming answer. The spinner keeps running — the
    /// request is not done — but the result area is no longer blank.
    func showStreamPreview(_ text: String) {
        lastStreamPreview = text
        guard streamRefitWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.streamRefitWorkItem = nil
            guard !self.lastStreamPreview.isEmpty else { return }
            self.resultTextView.string = self.lastStreamPreview
        }
        streamRefitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.streamRefitInterval, execute: work)
    }

    private func cancelStreamPreview() {
        streamRefitWorkItem?.cancel()
        streamRefitWorkItem = nil
        lastStreamPreview = ""
    }

    // MARK: - Spelling correction row

    /// Shows/hides the correction row. Suppressed when the model echoed the
    /// source unchanged or when the "correction" is just the translation —
    /// only a genuine spelling fix earns a row.
    private func setCorrectedText(_ text: String) {
        let fixed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = lastTranslatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = resultTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldShow = !fixed.isEmpty && fixed != source && fixed != translation
        correctedLabel.stringValue = shouldShow ? fixed : ""
        correctedLabel.toolTip = shouldShow ? fixed : nil
        correctedRow.isHidden = !shouldShow
        resizeForCorrectedRow()
    }

    /// Grows/shrinks the window by the correction row's height so the result
    /// area keeps its size. The top edge stays put (the window grows downward)
    /// and the frame is clamped to the screen.
    private func resizeForCorrectedRow() {
        guard let window else { return }
        var target: CGFloat = 0
        if !correctedRow.isHidden {
            // A wrapping label needs an explicit wrap width before its height
            // can be measured — the row's width is the card's inner width.
            let inner = window.frame.width - 32 - Theme.cardPadding * 2
            let reserved = correctedCaption.fittingSize.width
                + applyCorrectedButton.fittingSize.width + 12
            correctedLabel.preferredMaxLayoutWidth = max(60, inner - reserved)
            target = max(correctedLabel.intrinsicContentSize.height,
                         correctedCaption.fittingSize.height,
                         applyCorrectedButton.fittingSize.height) + Theme.rowSpacing
        }
        let delta = target - correctedRowHeight
        correctedRowHeight = target
        guard abs(delta) > 0.5 else { return }
        var frame = window.frame
        frame.size.height += delta
        frame.origin.y -= delta
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.y = max(frame.origin.y, visible.minY)
            frame.size.height = min(frame.size.height, visible.height)
        }
        window.setFrame(frame, display: true)
    }

    /// Replaces the input with the corrected English so the user can edit or
    /// copy it. The translation already used the fixed text, so nothing is
    /// re-translated here.
    @objc private func applyCorrectedClicked() {
        let corrected = correctedLabel.stringValue
        guard !corrected.isEmpty else { return }
        inputTextView.string = corrected
        prefillCount = nil
        setCorrectedText("")
        updateInputPhonetic(debounced: false)
        refreshSpeakButtons()
        setStatus("已应用纠正后的原文", color: .secondaryLabelColor, fades: true)
        window?.makeFirstResponder(inputTextView)
    }

    /// Single dismissal path (Esc / ⌘W / ⌘Q or the titlebar close button).
    func dismissWindow() {
        statusFadeWorkItem?.cancel()
        statusFadeWorkItem = nil
        saveFrame()
        SpeechService.shared.stop()
        // A dropped microphone must not keep listening behind a closed window.
        // cancel() is idempotent and also aborts a pending permission prompt.
        SpeechInputService.shared.cancel()
        refreshMicButton()
        window?.orderOut(nil)
    }

    // MARK: - Layout & actions

    private func buildLayout(in view: NSView) {
        inputTextView.font = .systemFont(ofSize: 14)
        inputTextView.isRichText = false
        inputTextView.allowsUndo = true
        inputTextView.onReturn = { [weak self] in self?.translateClicked() }
        let inputScroll = NSScrollView()
        inputScroll.documentView = inputTextView
        inputScroll.hasVerticalScroller = true
        inputScroll.borderType = .noBorder
        inputScroll.drawsBackground = false
        inputScroll.wantsLayer = true
        inputScroll.layer?.cornerRadius = 6
        inputScroll.layer?.masksToBounds = true
        inputScroll.translatesAutoresizingMaskIntoConstraints = false

        translateButton.target = self
        translateButton.action = #selector(translateClicked)

        clearButton.target = self
        clearButton.action = #selector(clearClicked)

        qrButton.target = self
        qrButton.action = #selector(qrClicked)

        historyButton.target = self
        historyButton.action = #selector(historyClicked)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        resultTextView.font = .systemFont(ofSize: 14)
        resultTextView.isEditable = false
        resultTextView.isSelectable = true
        resultTextView.isRichText = false
        resultTextView.backgroundColor = .textBackgroundColor
        let resultScroll = NSScrollView()
        resultScroll.documentView = resultTextView
        resultScroll.hasVerticalScroller = true
        resultScroll.borderType = .noBorder
        resultScroll.drawsBackground = false
        resultScroll.wantsLayer = true
        resultScroll.layer?.cornerRadius = 6
        resultScroll.layer?.masksToBounds = true
        resultScroll.translatesAutoresizingMaskIntoConstraints = false

        let buttonsRow = NSStackView(views: [translateButton, clearButton, qrButton,
                                             historyButton, spinner, statusLabel])
        buttonsRow.spacing = 12
        buttonsRow.alignment = .centerY

        // Spelling correction row: "拼写已纠正 <fixed text> [应用]". Hidden unless
        // the AI actually repaired a typo — the input is never overwritten
        // without the user asking. The label truncates instead of pushing the
        // card wider; the full text stays available as a tooltip.
        correctedCaption.font = Theme.caption()
        correctedCaption.textColor = Theme.accent
        correctedLabel.font = Theme.caption()
        correctedLabel.textColor = .secondaryLabelColor
        correctedLabel.lineBreakMode = .byTruncatingTail
        correctedLabel.maximumNumberOfLines = 2
        correctedLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyCorrectedButton.bezelStyle = .inline
        applyCorrectedButton.isBordered = false
        // A borderless button's title ignores contentTintColor — tint it via
        // the attributed title so the action reads as a link.
        applyCorrectedButton.attributedTitle = NSAttributedString(
            string: "应用",
            attributes: [.font: Theme.caption(), .foregroundColor: Theme.accent])
        applyCorrectedButton.toolTip = "用纠正后的原文替换输入框内容"
        applyCorrectedButton.target = self
        applyCorrectedButton.action = #selector(applyCorrectedClicked)
        correctedRow.orientation = .horizontal
        correctedRow.alignment = .firstBaseline
        correctedRow.spacing = 6
        correctedRow.addArrangedSubview(correctedCaption)
        correctedRow.addArrangedSubview(correctedLabel)
        correctedRow.addArrangedSubview(applyCorrectedButton)
        correctedRow.isHidden = true

        // Speaker buttons + IPA label live in the card headers.
        speakInputButton.target = self
        speakInputButton.action = #selector(speakInputClicked)
        speakResultButton.target = self
        speakResultButton.action = #selector(speakResultClicked)
        micButton.target = self
        micButton.action = #selector(micClicked)
        inputPhoneticLabel.font = .systemFont(ofSize: 11)
        inputPhoneticLabel.textColor = .secondaryLabelColor
        inputPhoneticLabel.lineBreakMode = .byTruncatingTail
        inputPhoneticLabel.isHidden = true
        // The header row is width-constrained: the IPA yields before the
        // title or the speaker button.
        inputPhoneticLabel.setContentCompressionResistancePriority(.defaultLow,
                                                                   for: .horizontal)

        let inputHeader = makeHeaderRow(title: "输入", phonetic: inputPhoneticLabel,
                                        button: speakInputButton, extraButtons: [micButton])
        let resultHeader = makeHeaderRow(title: "译文", phonetic: nil,
                                         button: speakResultButton)

        // Same grouped-card language as Settings / QR windows.
        let inputCard = Theme.card()
        inputCard.content.addArrangedSubview(inputHeader)
        inputCard.content.addArrangedSubview(inputScroll)
        inputCard.content.addArrangedSubview(correctedRow)
        inputCard.content.addArrangedSubview(buttonsRow)

        let resultCard = Theme.card()
        resultCard.content.addArrangedSubview(resultHeader)
        resultCard.content.addArrangedSubview(resultScroll)

        let stack = NSStackView(views: [inputCard, resultCard])
        stack.orientation = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            inputCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            resultCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            inputHeader.widthAnchor.constraint(
                equalTo: inputCard.widthAnchor, constant: -Theme.cardPadding * 2),
            resultHeader.widthAnchor.constraint(
                equalTo: resultCard.widthAnchor, constant: -Theme.cardPadding * 2),
            inputScroll.widthAnchor.constraint(
                equalTo: inputCard.widthAnchor, constant: -Theme.cardPadding * 2),
            correctedRow.widthAnchor.constraint(
                equalTo: inputCard.widthAnchor, constant: -Theme.cardPadding * 2),
            resultScroll.widthAnchor.constraint(
                equalTo: resultCard.widthAnchor, constant: -Theme.cardPadding * 2),
            inputScroll.heightAnchor.constraint(equalToConstant: 110),
            resultScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
    }

    /// Card header: [title] [phonetic] …spacer… [extra] [speaker].
    private func makeHeaderRow(title: String, phonetic: NSTextField?,
                               button: NSButton, extraButtons: [NSView] = []) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [Theme.sectionHeader(title)]
        if let phonetic { views.append(phonetic) }
        views.append(spacer)
        views.append(contentsOf: extraButtons)
        views.append(button)
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    // MARK: - Voice input

    /// ⌥⇧T: dictate hands-free — the transcript translates itself when it lands.
    /// Called on an already-open window too, so a second press stops the session.
    func startVoiceInput(autoTranslate: Bool) {
        let service = SpeechInputService.shared
        if service.isRecording {
            voiceAutoTranslate = false
            service.stop()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(inputTextView)
        voiceAutoTranslate = autoTranslate
        beginVoiceSession()
    }

    @objc private func micClicked() {
        let service = SpeechInputService.shared
        if service.isRecording {
            voiceAutoTranslate = false
            service.stop()
            return
        }
        voiceAutoTranslate = false
        beginVoiceSession()
    }

    private func beginVoiceSession() {
        let service = SpeechInputService.shared
        // Whatever is in the box stays: a transcript is appended after it, never
        // in place of it, so dictating over a half-written sentence is safe.
        voiceBase = inputTextView.string
        service.onPartial = { [weak self] text in
            self?.applyVoice(text: text, final: false)
        }
        service.onFinal = { [weak self] text in
            self?.applyVoice(text: text, final: true)
        }
        service.onStatus = { [weak self] status in
            self?.handleVoiceStatus(status)
        }
        service.start()
        refreshMicButton()
    }

    /// `final` false renders the live preview (the tail keeps changing), true
    /// commits the session's single answer and, for the hotkey path, translates.
    private func applyVoice(text: String?, final: Bool) {
        let body = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            inputTextView.string = voiceBase.isEmpty ? body : voiceBase + " " + body
            updateInputPhonetic(debounced: false)
            refreshSpeakButtons()
            let end = (inputTextView.string as NSString).length
            inputTextView.setSelectedRange(NSRange(location: end, length: 0))
        }
        guard final else {
            setStatus("正在聆听… 说完后再点一次麦克风", color: .secondaryLabelColor, fades: false)
            return
        }
        let shouldAutoTranslate = voiceAutoTranslate
        voiceAutoTranslate = false
        if body.isEmpty {
            setStatus("没有听清 — 请靠近麦克风再说一次", color: .systemRed, fades: true)
        } else {
            setStatus("语音已转写", color: .secondaryLabelColor, fades: true)
            if shouldAutoTranslate, isWindowVisibleAndKey {
                translateClicked()
            }
        }
        refreshMicButton()
    }

    private func handleVoiceStatus(_ status: SpeechInputService.Status) {
        switch status {
        case .recording:
            setStatus("正在聆听… 说完后再点一次麦克风", color: .secondaryLabelColor, fades: false)
        case .requestingPermission:
            setStatus("等待「语音识别」权限…", color: .secondaryLabelColor, fades: false)
        case .denied:
            setStatus("未获得语音识别权限", color: .systemRed, fades: false)
            SpeechPermission.showGuide()
        case .failed(let error):
            setStatus(error.message, color: .systemRed, fades: true)
        case .finished, .idle:
            break
        }
        refreshMicButton()
    }

    private var isWindowVisibleAndKey: Bool {
        guard let window else { return false }
        return window.isVisible && NSApp.isActive
    }

    /// Mic glyph follows the session: filled + accent while listening.
    private func refreshMicButton() {
        let recording = SpeechInputService.shared.isRecording
        Theme.setSymbol(recording ? "mic.fill" : "mic", on: micButton)
        micButton.contentTintColor = recording ? Theme.accent : .secondaryLabelColor
        micButton.toolTip = recording ? "停止语音输入" : "语音输入（⌥⇧T）"
    }

    // MARK: - Speech & phonetics

    @objc private func speakInputClicked() {
        SpeechService.shared.toggle(inputTextView.string)
    }

    @objc private func speakResultClicked() {
        SpeechService.shared.toggle(resultTextView.string)
    }

    /// Speaker glyphs + enabled state follow the current texts and the shared
    /// speech state (a stop from another surface must reset this window too).
    private func refreshSpeakButtons() {
        let input = inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = resultTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let speech = SpeechService.shared
        speakInputButton.isEnabled = !input.isEmpty
        speakResultButton.isEnabled = !result.isEmpty
        Theme.setSymbol(speech.isSpeaking(input) ? "stop.fill" : "speaker.wave.2",
                        on: speakInputButton)
        Theme.setSymbol(speech.isSpeaking(result) ? "stop.fill" : "speaker.wave.2",
                        on: speakResultButton)
        speakInputButton.toolTip = speech.isSpeaking(input) ? "停止朗读" : "朗读输入"
        speakResultButton.toolTip = speech.isSpeaking(result) ? "停止朗读" : "朗读译文"
    }

    /// Debounced IPA refresh — typing must not fire a dictionary lookup per
    /// keystroke. `debounced: false` is for programmatic writes (prefill /
    /// clear / restore), which never reach the text-view delegate.
    private func updateInputPhonetic(debounced: Bool) {
        phoneticWorkItem?.cancel()
        phoneticWorkItem = nil
        let text = inputTextView.string
        guard debounced else {
            applyPhonetic(for: text)
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.applyPhonetic(for: text) }
        phoneticWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func applyPhonetic(for text: String) {
        guard PhoneticService.isSingleEnglishWord(text) else {
            inputPhoneticLabel.stringValue = ""
            inputPhoneticLabel.isHidden = true
            return
        }
        PhoneticService.lookup(text) { [weak self] phonetic in
            guard let self else { return }
            // The input may have changed while the lookup ran.
            guard self.inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            self.inputPhoneticLabel.stringValue = phonetic ?? ""
            self.inputPhoneticLabel.isHidden = (phonetic ?? "").isEmpty
        }
    }

    @objc fileprivate func translateClicked() {
        let text = inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        setLoading(true)
        cancelStreamPreview()
        resultTextView.string = ""
        // A new request invalidates the previous correction note.
        lastTranslatedText = text
        setCorrectedText("")
        refreshSpeakButtons()
        onTranslate?(text)
    }

    @objc private func clearClicked() {
        inputTextView.string = ""
        resultTextView.string = ""
        prefillCount = nil
        setStatus("", color: .secondaryLabelColor, fades: false)
        LastTranslation.clear()
        setCorrectedText("")
        updateInputPhonetic(debounced: false)
        refreshSpeakButtons()
        window?.makeFirstResponder(inputTextView)
    }

    /// Generates a QR code for the current input (utils-5); the result is
    /// pinned as a floating image by AppDelegate.
    @objc private func qrClicked() {
        let text = inputTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            setStatus("请先输入要生成二维码的内容", color: .systemRed, fades: true)
            return
        }
        onGenerateQR?(text)
    }

    @objc private func historyClicked() {
        onShowHistory?()
    }

    /// A record picked in the history popover: refill input + result without
    /// re-running the request (the answer is already known).
    func applyHistoryRecord(_ record: TranslationRecord) {
        inputTextView.string = record.input
        resultTextView.string = record.output
        prefillCount = nil
        lastTranslatedText = record.input
        setCorrectedText("")
        updateInputPhonetic(debounced: false)
        refreshSpeakButtons()
        setStatus("已从历史回填 · 已复制",
                  color: .secondaryLabelColor, fades: true)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.output, forType: .string)
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Private

    /// Persists the current frame with an immediate flush so even a SIGTERM
    /// kill right after a move cannot lose it.
    private func saveFrame() {
        guard var frame = window?.frame else { return }
        // The correction row grows the window programmatically (and the frame
        // observers fire for that too). Persist the BASE size — without this
        // every launch would reopen with a stale extra row height baked in.
        if !correctedRow.isHidden, correctedRowHeight > 0 {
            frame.size.height -= correctedRowHeight
            frame.origin.y += correctedRowHeight
        }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameKey)
        UserDefaults.standard.synchronize()
    }

    /// Keeps the (possibly restored) frame on a visible screen — monitor
    /// configurations change between sessions. Centers when fully off-screen,
    /// otherwise clamps into the screen it overlaps most.
    private static func clampFrameToVisibleScreen(_ window: NSWindow) {
        let frame = window.frame
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard !screens.isEmpty else { return }
        if !screens.contains(where: { $0.intersects(frame) }) {
            window.center()
            return
        }
        let best = screens.max { lhs, rhs in
            (lhs.intersection(frame).width * lhs.intersection(frame).height)
                < (rhs.intersection(frame).width * rhs.intersection(frame).height)
        }
        guard let visible = best, visible != frame else { return }
        var clamped = frame
        clamped.origin.x = min(max(clamped.origin.x, visible.minX), visible.maxX - clamped.width)
        clamped.origin.y = min(max(clamped.origin.y, visible.minY), visible.maxY - clamped.height)
        window.setFrame(clamped, display: false)
    }

    /// Restores the persisted last translation into the reused window.
    private func restoreLastTranslation() {
        guard let last = LastTranslation.load() else { return }
        inputTextView.string = last.input
        resultTextView.string = last.result
        updateInputPhonetic(debounced: false)
        refreshSpeakButtons()
    }

    /// SINGLE status-write helper (It10 #1): always cancels any pending fade,
    /// then re-schedules the 3 s fade only for fade-eligible texts.
    private func setStatus(_ text: String, color: NSColor, fades: Bool) {
        statusFadeWorkItem?.cancel()
        statusFadeWorkItem = nil
        statusLabel.textColor = color
        statusLabel.stringValue = text
        guard fades, !text.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.statusLabel.stringValue = ""
        }
        statusFadeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func setSpinner(_ spinning: Bool) {
        if spinning {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
    }
}

// MARK: - NSTextViewDelegate

extension TranslationWindowController: NSTextViewDelegate {
    /// Typing updates the IPA label (debounced) and the speaker availability.
    /// It also drops the correction note: once the source is edited, the fix
    /// no longer describes what is in the box.
    func textDidChange(_ notification: Notification) {
        updateInputPhonetic(debounced: true)
        refreshSpeakButtons()
        setCorrectedText("")
    }
}

/// Input text view owning the Return key (It10 #2): plain Return → translate,
/// Shift+Return → newline. NSTextView's default keyDown inserts a newline, and
/// plain-Return key equivalents never reach performKeyEquivalent (no ⌘), so a
/// subclassed keyDown is the reliable interception point.
private final class TranslationInputTextView: NSTextView {
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36,
           !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.shift) {
            onReturn?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Content view handling the Esc and ⌘Q key equivalents (Return is handled by
/// the input text view subclass above). ⌘Q dismisses the WINDOW only — the app
/// stays resident in the menu bar (our invisible main menu deliberately has no
/// Quit item, so this is the only ⌘Q behavior in this window).
private final class TranslationContentView: NSView {
    fileprivate weak var controller: TranslationWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            controller?.dismissWindow()
            return true
        }
        if event.keyCode == 12, // Q
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
            controller?.dismissWindow()
            return true
        }
        if event.keyCode == 13, // W — standard close-window
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
            controller?.dismissWindow()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
