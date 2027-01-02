//
//  SpeechInputService.swift
//  jj-type
//
//  Dictation (speech-to-text) — the mirror image of SpeechService (which speaks).
//  One session at a time: AVAudioEngine feeds the microphone to
//  SFSpeechRecognizer and the transcription streams back as partial results.
//
//  Isolation contract (the module builds with SWIFT_DEFAULT_ACTOR_ISOLATION =
//  MainActor): this service is @MainActor, while the audio plumbing lives in
//  `SpeechInputSession`, which is `nonisolated` because AVAudioEngine fires its tap
//  block on a realtime audio thread. Nothing on that thread may touch main-actor
//  state, and MainActor.assumeIsolated must never be called from it (it traps on
//  this macOS). The realtime block only appends to its own request and measures a
//  level; it forwards Sendable values, and everything user-visible hops through
//  Task { @MainActor }.
//
//  The orange microphone dot is the API contract: EVERY exit path (final result,
//  cancel, error, watchdog, lost availability, TTS interlock, device change)
//  removes the tap, stops the engine and releases the recognition task. A leaked
//  task keeps the input hot forever — that is the bug this file is built around.
//
//  Two independent TCC grants are required (see SpeechPermission): 语音识别 and
//  麦克风. The mic is also released whenever JJType starts speaking, so the
//  recognizer never transcribes our own text-to-speech output.
//

import AVFoundation
import Foundation
import Speech

/// One recognition failure, reduced to Sendable values inside the callback thread
/// so the main-actor hop can carry it. Domain + code are what actually identify a
/// cause; `detail` keeps the system text for the log and the last-resort message.
nonisolated struct SpeechInputFailure: Sendable, Equatable {
    let domain: String
    let code: Int
    let detail: String

    init(error: Error) {
        let nsError = error as NSError
        domain = nsError.domain
        code = nsError.code
        detail = nsError.localizedDescription
    }

    /// The Speech frameworks answer in two domains: the long-standing private
    /// `kAFAssistantErrorDomain` and (macOS 14+) `SFSpeechErrorDomain`. Both are
    /// matched by substring — no symbol import, no hardcoded domain literal.
    var isSpeechDomain: Bool {
        let lowered = domain.lowercased()
        return lowered.contains("assistant") || lowered.contains("speech")
    }

    /// "Heard nothing worth transcribing" — the normal end of a silent session, so
    /// it must not surface as a failure.
    var isNoSpeech: Bool { isSpeechDomain && code == 1101 }

    var error: SpeechInputError {
        if isNoSpeech { return .recognitionFailed("没有听清任何内容") }
        if isSpeechDomain, code == 12 { return .recognitionFailed("识别超时，请重试") }
        // Server-side family: only reachable on the non on-device path.
        if isSpeechDomain, [203, 209, 211, 216, 217, 401, 1109].contains(code) {
            return .recognitionFailed("无法连接语音识别服务，请检查网络后重试（或在 系统设置 → 键盘 → 听写 中启用离线听写）")
        }
        // Model / language family (including on-device restrictions).
        if isSpeechDomain, [301, 302, 303, 1000, 1001, 1002, 216, 217].contains(code) {
            return .recognitionFailed("该语言的听写模型不可用，请在 系统设置 → 键盘 → 听写 中启用后重试")
        }
        return .recognitionFailed(detail.isEmpty ? "未知错误（\(code)）" : "\(detail)（\(code)）")
    }
}

/// User-facing dictation failures — every message is Chinese and names the fix.
nonisolated enum SpeechInputError: LocalizedError, Equatable {
    /// 语音识别 denied or restricted.
    case speechDenied
    /// 麦克风 denied or restricted.
    case microphoneDenied
    /// No usable capture device (the input node reports a 0 Hz format).
    case noInputDevice
    /// `AVAudioEngine.start()` failed.
    case engineFailed(String)
    /// No recognizer exists for any candidate locale on this machine.
    case languageUnsupported(String)
    /// A recognizer exists but reports itself unavailable (dictation model not
    /// downloaded, or the server path needs a network).
    case recognizerUnavailable(String)
    /// The recognition task failed mid-session.
    case recognitionFailed(String)
    /// Audio was taken away underneath us (device unplugged / default changed…).
    case interrupted(String)

    var message: String {
        switch self {
        case .speechDenied:
            return "未获得「语音识别」权限：请在 系统设置 → 隐私与安全性 → 语音识别 中允许 JJType"
        case .microphoneDenied:
            return "未获得「麦克风」权限：请在 系统设置 → 隐私与安全性 → 麦克风 中允许 JJType"
        case .noInputDevice:
            return "没有可用的麦克风输入设备，请在 系统设置 → 声音 → 输入 中选择一个"
        case .engineFailed(let detail):
            return "音频引擎启动失败：\(detail)"
        case .languageUnsupported(let localeID):
            return "本机不支持「\(localeID)」的语音识别，请在 系统设置 → 键盘 → 听写 中启用该语言，或改用中文 / 英文"
        case .recognizerUnavailable(let localeID):
            return "「\(localeID)」语音识别暂不可用：该语言的听写模型可能尚未下载完成，或使用在线识别时需要网络连接"
        case .recognitionFailed(let detail):
            return "语音识别失败：\(detail)"
        case .interrupted(let detail):
            return "语音输入已中断：\(detail)"
        }
    }

    var errorDescription: String? { message }
}

/// Shared dictation engine. The UI owns no AVFoundation state: install the four
/// callbacks, call `toggle(localeID:)`, render what comes back.
@MainActor
final class SpeechInputService: NSObject, SFSpeechRecognizerDelegate {
    static let shared = SpeechInputService()

    /// Lifecycle state, mirrored to the UI through `onStatus`.
    enum Status: Equatable {
        case idle
        /// A system permission prompt is on screen.
        case requestingPermission
        /// A grant was denied: macOS never re-prompts, so the UI's job here is
        /// `SpeechPermission.showGuide()` (the window names the missing pane).
        case denied
        case recording
        case finished(String)
        case failed(SpeechInputError)
    }

    // MARK: - Callback surface (every callback runs on the main actor)

    /// Progressive transcription — always the full latest text, never a delta
    /// (identical text is filtered out before the callback fires).
    var onPartial: ((String) -> Void)?
    /// Exactly one call per session: the final text, or nil when cancelled / empty.
    var onFinal: ((String?) -> Void)?
    /// 0…1 input level for the meter.
    var onLevel: ((Float) -> Void)?
    var onStatus: ((Status) -> Void)?

    // MARK: - Read-only state

    private(set) var status: Status = .idle
    /// Latest transcription. Kept after the session ends so the UI can still show
    /// what was heard; cleared on `cancel()`.
    private(set) var partialText = ""
    /// Locale actually in use (may differ from the requested identifier — only
    /// identifiers the system ships can be recognized).
    private(set) var activeLocaleID: String?

    var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    // MARK: - Tuning

    /// Auto-finish once neither the transcription nor an audible level moved for
    /// this long: a forgotten session must not keep the microphone open.
    static let silenceLimitSeconds: TimeInterval = 180
    /// Absolute cap, however active the speaker is.
    static let hardLimitSeconds: TimeInterval = 900
    /// After `endAudio()` the final result lands within a beat; when it never
    /// does, the newest partial is delivered so `onFinal` still fires exactly once
    /// (otherwise the UI would sit in 「转写中…」 forever).
    static let finalGraceSeconds: TimeInterval = 2
    /// Levels above this count as "someone is speaking" for the silence watchdog.
    static let activityThreshold: Float = 0.18

    private var session: SpeechInputSession?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var watchdog: Timer?
    private var finalGrace: Timer?
    private var startedAt = Date()
    private var lastActivityAt = Date()
    /// Set between "the user asked to finish" and the final delivery.
    private var isFinishing = false
    /// A permission prompt is in flight — a second click must not stack prompts.
    private var isRequestingPermission = false
    /// Bumped whenever a pending prompt is abandoned, so its late callback cannot
    /// open the microphone under a user who already cancelled.
    private var permissionGeneration = 0

    private override init() {
        super.init()
        // TTS interlock: JJType speaks from the translate window / result panel /
        // selection bar, and an open microphone would transcribe our own voice.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleSpeechStateChange),
                                               name: .jjTypeSpeechStateChanged,
                                               object: nil)
        // A default-input-device change stops the engine by itself; without this the
        // UI would keep showing 录音 while capturing nothing.
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(handleEngineConfigurationChange),
                                               name: .AVAudioEngineConfigurationChange,
                                               object: nil)
    }

    // MARK: - Public API

    /// Mic-button behavior: recording → finish, anything else → start.
    func toggle(localeID: String? = nil) {
        if isRecording || isFinishing || isRequestingPermission {
            stop()
        } else {
            start(localeID: localeID)
        }
    }

    /// Begin a dictation session. `localeID` accepts "zh-CN" / "en-US"; nil picks
    /// the system language with a supported fallback. A repeated call while
    /// recording just re-emits `.recording` (a double click must not error).
    func start(localeID: String? = nil) {
        if session != nil || isRequestingPermission {
            Self.log("start ignored: session already active (locale=\(activeLocaleID ?? "-"))")
            emit(.recording)
            return
        }
        // Never record over our own speech synthesis.
        if SpeechService.shared.currentText != nil {
            Self.log("start: stopping text-to-speech first")
            SpeechService.shared.stop()
        }
        let permission = SpeechPermission.check()
        guard permission.isGranted else {
            beginPermissionFlow(requestedLocale: localeID, state: permission)
            return
        }
        beginSession(requestedLocale: localeID)
    }

    /// User finished speaking: close the audio path, give the recognizer a beat for
    /// its final result, then deliver exactly one `onFinal`.
    func stop() {
        abandonPendingPermissionFlow()
        guard session != nil else {
            Self.log("stop: nothing to stop")
            emit(.idle)
            return
        }
        guard !isFinishing else {
            Self.log("stop ignored: already finishing")
            return
        }
        isFinishing = true
        Self.log("stop: microphone closed, waiting up to \(Self.finalGraceSeconds)s for the final result")
        closeAudioPath()
        invalidateWatchdog()
        let grace = Timer(timeInterval: Self.finalGraceSeconds, repeats: false) { [weak self] _ in
            let owner = self
            Task { @MainActor in owner?.deliverLatePartial() }
        }
        RunLoop.main.add(grace, forMode: .common)
        finalGrace = grace
    }

    /// Throw the session away (Esc / panel dismissed): no final text is delivered.
    func cancel() {
        abandonPendingPermissionFlow()
        guard session != nil || task != nil else {
            emit(.idle)
            return
        }
        Self.log("cancel: discarding \"\(Self.preview(partialText))\"")
        isFinishing = false
        teardown(reason: "cancel")
        partialText = ""
        emit(.idle)
        onFinal?(nil)
    }

    /// Hand the microphone over to playback — the UI calls this right before it
    /// speaks the dictated text. Whatever was recognized is delivered as the final
    /// result; nothing keeps recording behind the voice output.
    func stopForPlayback() {
        guard session != nil else { return }
        Self.log("stopForPlayback: releasing the microphone for text-to-speech")
        stop()
    }

    // MARK: - Session lifecycle

    /// Drops an in-flight permission prompt so its callback may no longer start a
    /// session. The OS dialog can be answered long after the user pressed the mic
    /// button a second time to cancel, and without this the microphone opened by
    /// itself while the UI said 已取消 — the orange dot is the whole contract here.
    private func abandonPendingPermissionFlow() {
        guard isRequestingPermission else { return }
        permissionGeneration += 1
        isRequestingPermission = false
        Self.log("pending permission prompt abandoned")
    }

    private func beginPermissionFlow(requestedLocale: String?, state: SpeechPermission.State) {
        if state.hasBlocked {
            Self.log("start refused: \(state.summary)")
            emit(.denied)
            return
        }
        Self.log("start: requesting permissions (\(state.summary))")
        emit(.requestingPermission)
        isRequestingPermission = true
        permissionGeneration += 1
        let generation = permissionGeneration
        SpeechPermission.request { [weak self] result in
            guard let self else { return }
            guard generation == self.permissionGeneration else {
                Self.log("permission callback ignored: prompt was cancelled by the user")
                return
            }
            self.isRequestingPermission = false
            if result.isGranted {
                Self.log("permissions granted: \(result.summary)")
                self.start(localeID: requestedLocale)
            } else {
                Self.log("permissions refused: \(result.summary)")
                self.emit(.denied)
            }
        }
    }

    private func beginSession(requestedLocale: String?) {
        let recognition: SFSpeechRecognizer
        let usedLocale: String
        do {
            (recognition, usedLocale) = try Self.makeRecognizer(for: requestedLocale)
        } catch let error as SpeechInputError {
            Self.log("recognizer unavailable: \(error.message)")
            emit(.failed(error))
            return
        } catch {
            let message = error.localizedDescription
            Self.log("recognizer unavailable: \(message)")
            emit(.failed(.recognitionFailed(message)))
            return
        }
        if !recognition.isAvailable {
            Self.log("recognizer \(usedLocale) exists but is unavailable (model not downloaded / offline)")
            emit(.failed(.recognizerUnavailable(usedLocale)))
            return
        }

        // Fresh engine + request per session: a request cannot be restarted after
        // endAudio(), and reusing an engine across a device change is what produced
        // "tap installed on a dead format".
        let levelHandler: @Sendable (Float) -> Void = { [weak self] level in
            let owner = self
            Task { @MainActor in owner?.receive(level: level) }
        }
        let newSession = SpeechInputSession(request: SpeechInputSession.makeRequest(),
                                           onLevel: levelHandler)
        let onDevice = recognition.supportsOnDeviceRecognition
        do {
            try newSession.start(onDevice: onDevice)
        } catch let error as SpeechInputError {
            Self.log("audio start failed: \(error.message)")
            newSession.shutdown()
            emit(.failed(error))
            return
        } catch {
            let message = error.localizedDescription
            Self.log("audio start failed: \(message)")
            newSession.shutdown()
            emit(.failed(.engineFailed(message)))
            return
        }

        recognition.delegate = self
        let newTask = recognition.recognitionTask(with: newSession.request) { [weak self] result, error in
            // Only Sendable values cross the hop: the result's text, whether it is
            // final, and the error's identity. The callback object itself never
            // leaves this thread.
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { SpeechInputFailure(error: $0) }
            Task { @MainActor in self?.receive(text: text, isFinal: isFinal, failure: failure) }
        }

        session = newSession
        recognizer = recognition
        task = newTask
        activeLocaleID = usedLocale
        isFinishing = false
        partialText = ""
        startedAt = Date()
        lastActivityAt = startedAt
        armWatchdog()
        emit(.recording)
        let format = newSession.activeFormat
        Self.log("session started locale=\(usedLocale) onDevice=\(onDevice) "
            + "sampleRate=\(Int(format?.sampleRate ?? 0)) channels=\(format?.channelCount ?? 0)")
    }

    /// Stop feeding audio without killing the microphone path: endAudio lets the
    /// recognizer emit its final result, `finish()` (rather than `cancel()`) keeps
    /// the in-flight hypothesis instead of dropping it.
    private func closeAudioPath() {
        session?.finishAudio()
        task?.finish()
        session?.shutdown()
    }

    /// Remove the tap, stop the engine, release the task + timers. Idempotent and
    /// the only way any path may leave a session — this is what keeps the orange
    /// microphone dot off.
    private func teardown(reason: String) {
        invalidateWatchdog()
        if let task, !task.isCancelled, !task.isFinishing {
            task.cancel()
        }
        session?.shutdown()
        session = nil
        task = nil
        recognizer?.delegate = nil
        recognizer = nil
        activeLocaleID = nil
        isFinishing = false
        Self.log("teardown(\(reason)): tap removed, engine stopped, task released")
    }

    private func complete(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        teardown(reason: "finished")
        emit(.finished(trimmed))
        onFinal?(trimmed.isEmpty ? nil : trimmed)
        Self.log("session finished: \"\(Self.preview(trimmed))\"")
    }

    private func fail(_ error: SpeechInputError) {
        teardown(reason: "failure")
        emit(.failed(error))
        onFinal?(nil)
    }

    /// The final result never landed — deliver the newest partial.
    private func deliverLatePartial() {
        guard isFinishing else { return }
        Self.log("final result did not arrive, delivering the last partial")
        complete(text: partialText)
    }

    private func emit(_ newStatus: Status) {
        status = newStatus
        onStatus?(newStatus)
    }

    // MARK: - Callbacks

    private func receive(text: String?, isFinal: Bool, failure: SpeechInputFailure?) {
        // A callback that arrives after the session was already closed (grace timer
        // won the race, or cancel() ran) must not deliver a second result.
        guard session != nil || isFinishing else {
            Self.log("late recognition callback ignored (session closed)")
            return
        }
        if let text, text != partialText {
            partialText = text
            lastActivityAt = Date()
            onPartial?(text)
            Self.log("partial chars=\(text.count) \"\(Self.preview(text))\"")
        }
        if isFinal {
            Self.log("final result received")
            complete(text: text ?? partialText)
            return
        }
        guard let failure else { return }
        if failure.isNoSpeech {
            // A silent session ending with nothing recognized: normal, not red.
            Self.log("no speech detected (\(failure.domain) \(failure.code))")
            complete(text: partialText)
            return
        }
        Self.log("recognition error \(failure.domain) \(failure.code) "
            + "desc=\(failure.detail) → \(failure.error.message)")
        fail(failure.error)
    }

    private func receive(level: Float) {
        guard session != nil, !isFinishing else { return }
        let clamped = max(0, min(1, level))
        if clamped > Self.activityThreshold { lastActivityAt = Date() }
        onLevel?(clamped)
    }

    // MARK: - Watchdog

    private func armWatchdog() {
        invalidateWatchdog()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            let owner = self
            Task { @MainActor in owner?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func invalidateWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
        finalGrace?.invalidate()
        finalGrace = nil
    }

    /// Bounded safety net: no session may outlive the silence or hard caps.
    private func tick() {
        guard session != nil, !isFinishing else { return }
        let now = Date()
        let idle = now.timeIntervalSince(lastActivityAt)
        let total = now.timeIntervalSince(startedAt)
        if total > Self.hardLimitSeconds {
            autoFinish(reason: "hard cap \(Int(Self.hardLimitSeconds))s reached")
        } else if idle > Self.silenceLimitSeconds {
            autoFinish(reason: "no speech growth for \(Int(Self.silenceLimitSeconds))s")
        }
    }

    private func autoFinish(reason: String) {
        Self.log("\(reason), auto-finishing")
        isFinishing = true
        closeAudioPath()
        invalidateWatchdog()
        complete(text: partialText)
    }

    // MARK: - Notifications

    @objc private func handleSpeechStateChange() {
        // Only an active utterance needs the microphone out of the way.
        guard SpeechService.shared.currentText != nil, session != nil else { return }
        Self.log("text-to-speech started, stopping the microphone")
        stopForPlayback()
    }

    @objc private func handleEngineConfigurationChange() {
        guard let session, !session.isRunning else { return }
        Self.log("audio engine stopped by the system (device change)")
        fail(.interrupted("输入设备发生变化"))
    }

    // MARK: - Locale resolution

    /// Picks a recognizer for `requested`, falling back through the system locale to
    /// Chinese / English (which every macOS carries). Throws `SpeechInputError`
    /// when this machine cannot do the job at all.
    private nonisolated static func makeRecognizer(
        for requested: String?
    ) throws -> (SFSpeechRecognizer, String) {
        let supported = Set(SFSpeechRecognizer.supportedLocales()
            .map { shortID($0.identifier) }
            .filter { !$0.isEmpty })
        var candidates = candidateLocaleIDs(requested: requested, current: Locale.current)
        var seen = Set<String>()
        candidates.removeAll { !seen.insert(shortID($0)).inserted }

        var supportedWithoutRecognizer: [String] = []
        for candidate in candidates where supported.contains(shortID(candidate)) {
            guard let recognition = SFSpeechRecognizer(locale: Locale(identifier: candidate)) else {
                supportedWithoutRecognizer.append(candidate)
                continue
            }
            return (recognition, candidate)
        }
        // `initWithLocale:` also falls back to the language the system keyboard uses
        // for dictation, so a locale absent from `supportedLocales()` can still yield a
        // working recognizer — try them before declaring the language unsupported.
        for candidate in candidates {
            if let recognition = SFSpeechRecognizer(locale: Locale(identifier: candidate)) {
                return (recognition, candidate)
            }
        }
        if let fallback = supportedWithoutRecognizer.first {
            throw SpeechInputError.recognizerUnavailable(fallback)
        }
        throw SpeechInputError.languageUnsupported(candidates.first ?? (requested ?? "未知语言"))
    }

    /// Ordered candidates: explicit request, system locale, its language + region,
    /// its bare language, then the two defaults this app targets.
    nonisolated static func candidateLocaleIDs(requested: String?,
                                              current: Locale) -> [String] {
        var candidates: [String] = []
        if let requested, !requested.isEmpty {
            candidates.append(normalize(requested))
        }
        let currentIdentifier = normalize(current.identifier)
        if !currentIdentifier.isEmpty { candidates.append(currentIdentifier) }

        // `zh_CN` → language zh / region CN; `zh-Hans-CN` → zh / CN. `Locale.current
        // .identifier` uses underscores on macOS, while the Speech locales use dashes.
        let parts = currentIdentifier.split(separator: "-").map(String.init)
        if let language = parts.first, !language.isEmpty {
            candidates.append(language)
            if parts.count > 1, let region = parts.last, region.count == 2 || region.count == 3 {
                candidates.append("\(language)-\(region.uppercased())")
            }
        }
        candidates.append("zh-CN")
        candidates.append("en-US")
        return candidates
    }

    /// `zh_CN` / `zh-Hans-CN` must compare equal to their dashed forms.
    nonisolated static func normalize(_ identifier: String) -> String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
    }

    /// Comparison key: `zh-Hans-CN` → `zh-CN`. Speech reports its locales WITH a
    /// script subtag while user settings never carry one, so an exact string match
    /// against `supportedLocales()` would reject the very language we ask for.
    nonisolated static func shortID(_ identifier: String) -> String {
        normalize(identifier)
            .split(separator: "-")
            .filter { !isScriptSubtag($0) }
            .joined(separator: "-")
    }

    /// A script subtag is exactly four letters with an uppercase first (`Hans`, `Hant`);
    /// language (`zh`) and region (`CN`, `USA`) subtags never match that shape.
    private nonisolated static func isScriptSubtag(_ part: Substring) -> Bool {
        guard part.count == 4, let first = part.first, first.isUppercase else { return false }
        return part.dropFirst().allSatisfy { $0.isLowercase }
    }

    // MARK: - Diagnostics

    /// speech.log (same directory + rotation rules as ai.log). A release build's
    /// NSLog reaches neither the unified log nor stderr on this machine, so a silent
    /// mic failure would otherwise be undebuggable. MainActor because
    /// `DiagnosticLog` is (module default isolation) — every call site here is
    /// already on the main actor; the realtime audio path never logs.
    static func log(_ message: String) {
        DiagnosticLog.note("speech: " + message, file: "speech.log")
    }

    nonisolated static func preview(_ text: String) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        return oneLine.count > 80 ? String(oneLine.prefix(80)) + "…" : oneLine
    }
}

// MARK: - SFSpeechRecognizerDelegate

extension SpeechInputService {
    /// Not guaranteed on the main queue — hop instead of assuming isolation.
    nonisolated func speechRecognizer(_ speechRecognizer: SFSpeechRecognizer,
                                      availabilityDidChange available: Bool) {
        let localeID = speechRecognizer.locale.identifier
        Task { @MainActor in
            Self.log("recognizer \(localeID) availability → \(available)")
            guard !available, self.session != nil else { return }
            guard !self.isFinishing else {
                Self.log("availability lost while finishing — the grace timer covers it")
                return
            }
            // Availability lost mid-session means no further results will ever
            // arrive: close the microphone and keep what was already recognized
            // instead of leaving the session on 录音 until the watchdog.
            Self.log("availability lost during session, finishing with the partial text")
            self.complete(text: self.partialText)
        }
    }
}

// MARK: - Audio plumbing

/// Owns the AVAudioEngine + the buffer request for ONE session. `nonisolated` on
/// purpose: `installTap` fires its block on a realtime audio thread, where
/// main-actor state is off limits.
///
/// `@unchecked Sendable` because the only cross-thread mutable state is
/// `lastLevelEmission`, read and written under `levelLock`; the engine and request
/// are configured/torn down exclusively from the main actor, while the realtime
/// thread only calls `append(_:)` (documented for exactly this pattern).
nonisolated final class SpeechInputSession: @unchecked Sendable {
    /// ~85 ms at 48 kHz — coarse enough for the realtime thread, fine enough for a
    /// responsive meter.
    static let bufferFrames: AVAudioFrameCount = 4096
    /// Meter emissions per second, capped on the audio thread.
    static let levelEmissionInterval: TimeInterval = 0.06

    let engine = AVAudioEngine()
    let request: SFSpeechAudioBufferRecognitionRequest

    /// Called from the audio thread; the closure hops to the main actor itself.
    private let onLevel: @Sendable (Float) -> Void
    private let levelLock = NSLock()
    private var lastLevelEmission: TimeInterval = 0
    private var hasTap = false

    /// Format the tap was installed with (nil before `start()` / after `shutdown()`).
    private(set) var activeFormat: AVAudioFormat?

    init(request: SFSpeechAudioBufferRecognitionRequest,
         onLevel: @escaping @Sendable (Float) -> Void) {
        self.request = request
        self.onLevel = onLevel
    }

    /// A fresh request per session — one cannot be restarted after `endAudio()`.
    static func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        newRequest.shouldReportPartialResults = true
        newRequest.taskHint = .dictation
        // macOS 13+: dictation otherwise comes back without punctuation, which makes
        // a dictated sentence hard for the AI step (and the user) to read.
        newRequest.addsPunctuation = true
        return newRequest
    }

    /// Install the tap on the hardware format and start the engine. Throws
    /// `SpeechInputError` for the two real cases (no device / engine refuses).
    func start(onDevice: Bool) throws {
        let input = engine.inputNode
        // The tap MUST use the input node's own format: any other sample rate trips
        // AVFAudio's "format.sampleRate == hwFormat.sampleRate" assertion.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeechInputError.noInputDevice
        }
        // On-device keeps dictation working with no network at all; when the machine
        // cannot do it we stay on the server path.
        request.requiresOnDeviceRecognition = onDevice
        activeFormat = format
        engine.prepare()
        // Weak self: the engine owns the block and the session owns the engine, so a
        // strong capture would be a cycle. The request is held strongly because it
        // must outlive any in-flight buffer.
        input.installTap(onBus: 0,
                         bufferSize: Self.bufferFrames,
                         format: format) { [weak self, request] buffer, _ in
            request.append(buffer)
            self?.emitLevel(from: buffer)
        }
        hasTap = true
        do {
            try engine.start()
        } catch {
            // Never leave a tap behind a failed engine start.
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
            activeFormat = nil
            throw SpeechInputError.engineFailed(error.localizedDescription)
        }
    }

    var isRunning: Bool { engine.isRunning }

    /// Tell the recognizer no more audio is coming so it can produce its final
    /// result. Call BEFORE `shutdown()` when the text is wanted.
    func finishAudio() {
        request.endAudio()
    }

    /// Kill the microphone. Idempotent, safe on every exit path.
    func shutdown() {
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        if engine.isRunning {
            engine.stop()
        }
        activeFormat = nil
    }

    // MARK: - Level metering (realtime thread)

    private func emitLevel(from buffer: AVAudioPCMBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        levelLock.lock()
        let due = now - lastLevelEmission >= Self.levelEmissionInterval
        if due { lastLevelEmission = now }
        levelLock.unlock()
        guard due else { return }
        onLevel(Self.level(of: buffer))
    }

    /// RMS → 0…1 meter. Speech sits around -50…-10 dBFS, so that band is mapped
    /// linearly; a raw RMS value would leave the meter pinned near zero.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channels = buffer.floatChannelData else { return 0 }
        let channelCount = min(Int(buffer.format.channelCount), 2)
        guard channelCount > 0 else { return 0 }
        var sum = 0.0
        var counted = 0
        for channel in 0..<channelCount {
            // `channels` is already unwrapped, so the subscript is non-optional.
            let samples = channels[channel]
            for frame in 0..<frames {
                let value = Double(samples[frame])
                sum += value * value
            }
            counted += frames
        }
        guard counted > 0, sum > 0 else { return 0 }
        let rms = (sum / Double(counted)).squareRoot()
        let decibels = 20 * log10(rms)
        return Float(max(0, min(1, (decibels + 50) / 40)))
    }
}
