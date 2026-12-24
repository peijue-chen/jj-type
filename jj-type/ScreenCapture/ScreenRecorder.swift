//
//  ScreenRecorder.swift
//  jj-type
//
//  Region video recording: one ScreenCaptureKit stream feeds an AVAssetWriter
//  (HEVC by default, H.264 on request / fallback — MP4). nonisolated — samples
//  arrive on a dedicated serial queue and nothing here may touch the main actor.
//
//  Our own windows (HUD / border) are excluded through the content filter, so
//  the recording chrome can never leak into the video. `includeOwnWindows`
//  switches to excluding only those chrome windows, so the rest of JJType
//  (pins, result panels…) can be recorded on purpose.
//

import AVFoundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox

// MARK: - Options

nonisolated enum RecordingQuality: String, Codable, CaseIterable, Sendable {
    case high
    case medium
    case low

    var displayName: String {
        switch self {
        case .high: return "高"
        case .medium: return "中"
        case .low: return "低"
        }
    }

    /// Bits per pixel per frame (before the codec factor); screen content with
    /// text stays legible at ~0.08 and above, so the presets are spaced around
    /// that after HEVC's 0.7 multiplier.
    var bitsPerPixel: Double {
        switch self {
        case .high: return 0.16
        case .medium: return 0.11
        case .low: return 0.07
        }
    }
}

/// HEVC reaches the same visual quality at a lower bitrate and is hardware
/// accelerated on every Mac that runs this app; H.264 stays as the explicit
/// compatibility choice (HEVC in MP4 is not playable by some older players).
nonisolated enum RecordingCodec: String, Codable, CaseIterable, Sendable {
    case hevc
    case h264

    var displayName: String {
        switch self {
        case .hevc: return "高效（HEVC / H.265，推荐）"
        case .h264: return "兼容（H.264）"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }

    var profileLevel: String {
        switch self {
        case .hevc: return kVTProfileLevel_HEVC_Main_AutoLevel as String
        case .h264: return AVVideoProfileLevelH264HighAutoLevel
        }
    }

    /// Equal visual quality at roughly this share of H.264's bitrate.
    var bitrateFactor: Double {
        switch self {
        case .hevc: return 0.7
        case .h264: return 1.0
        }
    }
}

nonisolated struct RecordingOptions: Sendable {
    var frameRate: Int = 30
    var quality: RecordingQuality = .medium
    var codec: RecordingCodec = .hevc
    var showsCursor: Bool = true
    /// When true every JJType window is recorded EXCEPT the recording chrome
    /// (border + HUD), so the app can demo its own floating UI. When false the
    /// whole process is excluded, like the screenshot pipeline's default.
    var includeOwnWindows: Bool = false
    /// Capture the sound the system is playing (excludes JJType's own audio).
    var capturesSystemAudio: Bool = false
    /// Capture the microphone (macOS 15+). Both sources are mixed into one
    /// AAC track so every player can play the result.
    var capturesMicrophone: Bool = false

    var capturesAnyAudio: Bool { capturesSystemAudio || capturesMicrophone }
}

/// What the capture overlay needs at record time: the recording parameters and
/// where the file goes.
nonisolated struct RecordingConfiguration: Sendable {
    var options: RecordingOptions
    var directory: URL
}

nonisolated enum ScreenRecordingError: LocalizedError {
    case permissionDenied
    case displayMissing
    case microphonePermissionDenied
    case microphoneUnsupported
    case writerSetupFailed(String)
    case captureFailed(String)
    case noFrames
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得「屏幕录制」权限，请在系统设置中授权后重启 JJType"
        case .displayMissing:
            return "找不到选区所在的显示器，请重试"
        case .microphonePermissionDenied:
            return "未获得「麦克风」权限，请在系统设置 → 隐私与安全性 → 麦克风 中允许 JJType 后重试"
        case .microphoneUnsupported:
            return "录制麦克风需要 macOS 15 及以上版本，请关闭「录制麦克风」后重试"
        case .writerSetupFailed(let message):
            return "无法创建录制文件：\(message)"
        case .captureFailed(let message):
            return "启动录制失败：\(message)"
        case .noFrames:
            return "没有捕获到任何画面，请重试"
        case .writeFailed(let message):
            return "写入录制文件失败：\(message)"
        }
    }
}

// MARK: - Recorder

/// State is confined to the serial output queue: ScreenCaptureKit delivers
/// samples there, and every mutation (start / finish / failure) is dispatched
/// onto it as well, so `@unchecked Sendable` is backed by that queue discipline.
nonisolated final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Fires once when the stream dies on its own (display unplugged, permission
    /// revoked mid-session). The controller still has to call `stop()`.
    var onFailure: (@Sendable (String) -> Void)?

    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let options: RecordingOptions
    private let outputURL: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let audioMixer: RecordingAudioMixer?
    private let audioFormatDescription: CMAudioFormatDescription?
    private let queue = DispatchQueue(label: "com.aigens.jj-type.screen-recorder", qos: .userInitiated)

    private var stream: SCStream?
    private var sessionStarted = false
    private var sessionStartTime: CMTime = .zero
    private var finishRequested = false
    private var failureReported = false
    private var framesWritten = 0
    private var audioFramesWritten = 0
    /// Mixed audio waiting for the first video frame to pin the writer's
    /// session start, or waiting for the encoder to accept more data.
    private var audioBacklog: [(startFrame: Int64, samples: [Float])] = []
    private var audioBacklogFrames = 0
    private var running = false

    private init(filter: SCContentFilter,
                 configuration: SCStreamConfiguration,
                 pixelWidth: Int,
                 pixelHeight: Int,
                 options: RecordingOptions,
                 outputURL: URL) throws {
        self.filter = filter
        self.configuration = configuration
        self.options = options
        self.outputURL = outputURL

        let resolution: (width: Int, height: Int) = (pixelWidth, pixelHeight)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            throw ScreenRecordingError.writerSetupFailed(error.localizedDescription)
        }
        // Fall back to H.264 on a machine whose encoder rejects HEVC so
        // recording never just fails with "unsupported parameters".
        var codec = options.codec
        if codec == .hevc {
            let hevcSettings = Self.settings(codec: .hevc,
                                             resolution: resolution,
                                             options: options)
            if !writer.canApply(outputSettings: hevcSettings, forMediaType: .video) {
                codec = .h264
            }
        }
        let settings = Self.settings(codec: codec, resolution: resolution, options: options)
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw ScreenRecordingError.writerSetupFailed("当前设备不支持所选编码参数")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw ScreenRecordingError.writerSetupFailed("无法添加视频轨道")
        }
        writer.add(input)

        // Audio is optional: when enabled the system-audio and microphone
        // streams are mixed into one AAC track. The writer accepts PCM
        // sample buffers and encodes them itself.
        var audioInput: AVAssetWriterInput?
        var audioMixer: RecordingAudioMixer?
        var audioFormatDescription: CMAudioFormatDescription?
        if options.capturesAnyAudio {
            let audioSettings = RecordingAudioBuffers.outputSettings()
            guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
                throw ScreenRecordingError.writerSetupFailed("当前设备不支持音频编码参数")
            }
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audio.expectsMediaDataInRealTime = true
            guard writer.canAdd(audio) else {
                throw ScreenRecordingError.writerSetupFailed("无法添加音频轨道")
            }
            writer.add(audio)
            guard let formatDescription = RecordingAudioBuffers.makeFormatDescription() else {
                throw ScreenRecordingError.writerSetupFailed("无法创建音频格式")
            }
            audioInput = audio
            audioMixer = RecordingAudioMixer(capturesSystemAudio: options.capturesSystemAudio,
                                             capturesMicrophone: options.capturesMicrophone)
            audioFormatDescription = formatDescription
        }

        self.writer = writer
        self.input = input
        self.audioInput = audioInput
        self.audioMixer = audioMixer
        self.audioFormatDescription = audioFormatDescription
        super.init()
    }

    // MARK: - Factory

    static func make(displayID: CGDirectDisplayID,
                     displayFrame: CGRect,
                     selection: CGRect,
                     options: RecordingOptions,
                     outputURL: URL,
                     excludingWindowIDs: [CGWindowID] = []) async throws -> ScreenRecorder {
        if options.capturesMicrophone {
            if #available(macOS 15.0, *) {
                try await ensureMicrophoneAccess()
            } else {
                throw ScreenRecordingError.microphoneUnsupported
            }
        }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)
        } catch {
            throw ScreenRecordingError.permissionDenied
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenRecordingError.displayMissing
        }

        let ownApps = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
        }
        let filter: SCContentFilter
        if options.includeOwnWindows {
            // Record every JJType window (pins, panels…) but keep the border and
            // HUD out: they are listed in `excludingWindowIDs`.
            let excluded = content.windows.filter {
                excludingWindowIDs.contains(CGWindowID($0.windowID))
            }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        } else {
            // Never record ourselves: the border, the HUD and pinned shots would
            // be baked into every frame.
            filter = SCContentFilter(display: display,
                                     excludingApplications: ownApps,
                                     exceptingWindows: [])
        }
        let contentRect = filter.contentRect
        let scale = CGFloat(filter.pointPixelScale)

        // AppKit global (bottom-left) → the display's content coordinates
        // (top-left origin), matching ScrollFrameSource's mapping.
        let localX = selection.minX - displayFrame.minX
        let localTop = displayFrame.maxY - selection.maxY
        let sourceRect = CGRect(x: contentRect.minX + localX,
                                y: contentRect.minY + localTop,
                                width: selection.width,
                                height: selection.height)

        let pixelWidth = max(2, Int((selection.width * scale).rounded()))
        let pixelHeight = max(2, Int((selection.height * scale).rounded()))

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = pixelWidth
        configuration.height = pixelHeight
        configuration.scalesToFit = false
        configuration.showsCursor = options.showsCursor
        configuration.captureResolution = .best
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1,
                                                   timescale: CMTimeScale(max(1, options.frameRate)))
        configuration.queueDepth = 8
        configuration.capturesAudio = options.capturesSystemAudio
        if options.capturesAnyAudio {
            configuration.sampleRate = Int(RecordingAudioFormat.sampleRate)
            configuration.channelCount = RecordingAudioFormat.channelCount
            // Never record JJType's own sounds (TTS, toasts…).
            configuration.excludesCurrentProcessAudio = true
        }
        if options.capturesMicrophone {
            if #available(macOS 15.0, *) {
                configuration.captureMicrophone = true
            }
        }

        return try ScreenRecorder(filter: filter,
                                  configuration: configuration,
                                  pixelWidth: pixelWidth,
                                  pixelHeight: pixelHeight,
                                  options: options,
                                  outputURL: outputURL)
    }

    // MARK: - Lifecycle

    func start() async throws {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if options.capturesSystemAudio {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            }
            if #available(macOS 15.0, *), options.capturesMicrophone {
                try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
            }
        } catch {
            throw ScreenRecordingError.captureFailed(error.localizedDescription)
        }
        self.stream = stream

        // The writer must be writing before the first sample is appended.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.writer.startWriting() else {
                    continuation.resume(throwing: ScreenRecordingError.writerSetupFailed(
                        self.writer.error?.localizedDescription ?? "无法启动写入"))
                    return
                }
                continuation.resume()
            }
        }

        do {
            try await stream.startCapture()
        } catch {
            queue.async {
                self.writer.cancelWriting()
                try? FileManager.default.removeItem(at: self.outputURL)
            }
            throw ScreenRecordingError.captureFailed(error.localizedDescription)
        }
        queue.async { self.running = true }
    }

    /// Stops the stream and finalizes the file. Safe to call exactly once.
    func stop() async -> Result<URL, Error> {
        queue.sync { finishRequested = true }
        if let stream {
            try? await stream.stopCapture()
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Result<URL, Error>, Never>) in
            queue.async { self.finishWriter(continuation) }
        }
    }

    /// Used when a session is cancelled before it ever started.
    func abort() {
        Task { _ = await stop() }
    }

    var isRecording: Bool {
        queue.sync { running && !finishRequested }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        // Already on `queue`.
        if outputType == .screen {
            handleVideoSample(sampleBuffer)
            return
        }
        if outputType == .audio {
            handleAudioSample(sampleBuffer, source: .system)
            return
        }
        if #available(macOS 15.0, *), outputType == .microphone {
            handleAudioSample(sampleBuffer, source: .microphone)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid else { return }
        // Idle / blank frames arrive when the region does not change; they carry
        // no image buffer and must not start the session.
        if let raw = CMGetAttachment(sampleBuffer,
                                     key: SCStreamFrameInfo.status.rawValue as CFString,
                                     attachmentModeOut: nil) as? NSNumber,
           let status = SCFrameStatus(rawValue: raw.intValue),
           status != .complete {
            return
        }
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        guard !finishRequested else { return }

        if writer.status == .failed {
            reportFailure(writer.error?.localizedDescription ?? "视频写入失败")
            return
        }
        guard writer.status == .writing else { return }

        let startedSessionNow = !sessionStarted
        if startedSessionNow {
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            sessionStartTime = timestamp
            writer.startSession(atSourceTime: timestamp)
            sessionStarted = true
        }
        if input.append(sampleBuffer) {
            framesWritten += 1
        } else if writer.status == .failed {
            reportFailure(writer.error?.localizedDescription ?? "写入视频帧失败")
        }
        if startedSessionNow {
            pumpAudioBacklog()
        }
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, source: RecordingAudioMixer.Source) {
        guard !finishRequested else { return }
        guard writer.status == .writing else { return }
        let now = ProcessInfo.processInfo.systemUptime
        audioMixer?.ingest(sampleBuffer: sampleBuffer, source: source, now: now)
        drainAudio(now: now, force: false)
    }

    private func drainAudio(now: TimeInterval, force: Bool) {
        guard let mixer = audioMixer else { return }
        for chunk in mixer.drain(now: now, force: force) {
            appendAudioChunk(startFrame: chunk.startFrame, samples: chunk.samples)
        }
    }

    private func appendAudioChunk(startFrame: Int64, samples: [Float]) {
        guard audioInput != nil else { return }
        let channels = RecordingAudioFormat.channelCount
        let frames = samples.count / channels
        guard frames > 0 else { return }

        // Never let audio start the writer session: the session must begin at
        // the first video frame's PTS, otherwise a slightly earlier video
        // frame would land before the session start. Buffer until then.
        audioBacklog.append((startFrame, samples))
        audioBacklogFrames += frames
        if audioBacklogFrames > Int(RecordingAudioFormat.sampleRate) * 10 {
            while audioBacklogFrames > Int(RecordingAudioFormat.sampleRate) * 10,
                  !audioBacklog.isEmpty {
                let dropped = audioBacklog.removeFirst()
                audioBacklogFrames -= dropped.samples.count / channels
            }
        }
        pumpAudioBacklog()
    }

    private func pumpAudioBacklog() {
        guard sessionStarted, let audioInput, let audioFormatDescription else { return }
        let channels = RecordingAudioFormat.channelCount
        while !audioBacklog.isEmpty {
            guard audioInput.isReadyForMoreMediaData else { return }
            var chunk = audioBacklog.removeFirst()
            audioBacklogFrames -= chunk.samples.count / channels

            // Drop frames before the session start so the writer never sees a
            // backward timestamp.
            let startSeconds = CMTimeGetSeconds(sessionStartTime)
            let chunkSeconds = Double(chunk.startFrame) / RecordingAudioFormat.sampleRateDouble
            if chunkSeconds < startSeconds - 0.000001 {
                let dropFrames = Int(((startSeconds - chunkSeconds) * RecordingAudioFormat.sampleRateDouble).rounded(.up))
                let totalFrames = chunk.samples.count / channels
                guard dropFrames < totalFrames else { continue }
                chunk.samples.removeFirst(dropFrames * channels)
                chunk.startFrame += Int64(dropFrames)
            }

            guard let sampleBuffer = RecordingAudioBuffers.makeSampleBuffer(
                startFrame: chunk.startFrame,
                samples: chunk.samples,
                formatDescription: audioFormatDescription) else { continue }
            if audioInput.append(sampleBuffer) {
                audioFramesWritten += chunk.samples.count / channels
            } else if writer.status == .failed {
                reportFailure(writer.error?.localizedDescription ?? "写入音频失败")
                audioBacklog.removeAll()
                audioBacklogFrames = 0
                return
            } else {
                // Not an error, just not accepted now: put it back and retry
                // when the next chunk arrives.
                audioBacklog.insert(chunk, at: 0)
                audioBacklogFrames += chunk.samples.count / channels
                return
            }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            // A stop we asked for is not a failure.
            guard !self.finishRequested else { return }
            self.reportFailure("录制意外中断：\(error.localizedDescription)")
        }
    }

    // MARK: - Private

    private func finishWriter(_ continuation: CheckedContinuation<Result<URL, Error>, Never>) {
        running = false
        if failureReported || !sessionStarted || framesWritten == 0 {
            if writer.status == .writing {
                writer.cancelWriting()
            }
            cleanupFile()
            let error = writer.error ?? ScreenRecordingError.noFrames
            continuation.resume(returning: .failure(error))
            return
        }
        // Flush audio still waiting for a lagging source before closing.
        drainAudio(now: ProcessInfo.processInfo.systemUptime, force: true)
        if failureReported || writer.status == .failed {
            if writer.status == .writing {
                writer.cancelWriting()
            }
            cleanupFile()
            continuation.resume(returning: .failure(
                writer.error ?? ScreenRecordingError.writeFailed("写入失败")))
            return
        }
        audioInput?.markAsFinished()
        input.markAsFinished()
        writer.finishWriting {
            if self.writer.status == .completed {
                continuation.resume(returning: .success(self.outputURL))
            } else {
                self.cleanupFile()
                continuation.resume(returning: .failure(
                    self.writer.error ?? ScreenRecordingError.writeFailed("写入视频失败")))
            }
        }
    }

    private static func ensureMicrophoneAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                throw ScreenRecordingError.microphonePermissionDenied
            }
        default:
            throw ScreenRecordingError.microphonePermissionDenied
        }
    }

    private func reportFailure(_ message: String) {
        guard !failureReported else { return }
        failureReported = true
        running = false
        onFailure?(message)
    }

    private func cleanupFile() {
        try? FileManager.default.removeItem(at: outputURL)
    }

    private static func settings(codec: RecordingCodec,
                                 resolution: (width: Int, height: Int),
                                 options: RecordingOptions) -> [String: Any] {
        // Frame reordering (B-frames) stays ON: the encoder spends fewer bits
        // per frame, and screen recordings are encoded ahead of real time in
        // practice, so the added latency never trails the capture.
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate(width: resolution.width,
                                              height: resolution.height,
                                              codec: codec,
                                              options: options),
            AVVideoProfileLevelKey: codec.profileLevel,
            AVVideoMaxKeyFrameIntervalKey: max(1, options.frameRate * 2),
            AVVideoExpectedSourceFrameRateKey: options.frameRate,
            AVVideoAllowFrameReorderingKey: true,
        ]
        return [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: resolution.width,
            AVVideoHeightKey: resolution.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    private static func bitrate(width: Int,
                                height: Int,
                                codec: RecordingCodec,
                                options: RecordingOptions) -> Int {
        let raw = Double(width) * Double(height) * Double(options.frameRate)
            * options.quality.bitsPerPixel * codec.bitrateFactor
        return Int(min(max(raw, 2_000_000), 80_000_000))
    }
}
