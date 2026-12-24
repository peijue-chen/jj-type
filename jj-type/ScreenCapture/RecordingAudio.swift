//
//  RecordingAudio.swift
//  jj-type
//
//  Audio capture support for ScreenRecorder: normalizes ScreenCaptureKit
//  system-audio / microphone sample buffers to one canonical stereo 48 kHz
//  Float32 layout and mixes both streams into a single PTS-aligned timeline,
//  so the MP4 holds one AAC track every player can play (two tracks would
//  leave the microphone silent in players that only play the first one).
//
//  Everything here runs on the recorder's serial queue — nothing may touch
//  the main actor.
//

@preconcurrency import AVFoundation
@preconcurrency import AudioToolbox
import CoreMedia

nonisolated enum RecordingAudioFormat {
    static let sampleRate: Int64 = 48_000
    static let sampleRateDouble: Double = 48_000
    static let channelCount: Int = 2
}

// MARK: - Converter

/// Converts raw ScreenCaptureKit audio sample buffers (system audio is
/// 48 kHz stereo Float32; the microphone keeps its device-native format) into
/// interleaved stereo Float32 at 48 kHz. Reuses one AVAudioConverter per
/// source; each buffer is drained and flushed with `.endOfStream` then reset,
/// so the per-buffer output frame count matches the input duration exactly
/// (a streaming converter holds its resampler tail back until the next buffer,
/// which would leave a gap on the PTS-derived frame grid).
nonisolated final class RecordingAudioConverter {
    let format: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    init?() {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: RecordingAudioFormat.sampleRateDouble,
                                         channels: AVAudioChannelCount(RecordingAudioFormat.channelCount),
                                         interleaved: true) else {
            return nil
        }
        self.format = format
    }

    /// Returns the canonical interleaved stereo samples and the frame index
    /// (in 48 kHz frames, derived from the sample buffer's PTS) of the first one.
    func convert(_ sampleBuffer: CMSampleBuffer) -> (startFrame: Int64, samples: [Float])? {
        guard sampleBuffer.isValid else { return nil }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, !pts.isIndefinite else { return nil }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription),
              let inputFormat = AVAudioFormat(streamDescription: asbdPointer) else {
            return nil
        }

        var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &needed,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: nil)
        let allocationSize = max(needed, MemoryLayout<AudioBufferList>.size)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: allocationSize,
                                                       alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: storage.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: allocationSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }

        let ablPointer = UnsafePointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                           bufferListNoCopy: ablPointer,
                                           deallocator: nil) else {
            return nil
        }
        input.frameLength = AVAudioFrameCount(frameCount)

        let samples = withExtendedLifetime(blockBuffer) {
            convertToCanonical(input)
        }
        guard let samples, !samples.isEmpty else { return nil }
        let startFrame = Int64((CMTimeGetSeconds(pts) * RecordingAudioFormat.sampleRateDouble).rounded())
        return (startFrame, samples)
    }

    private func convertToCanonical(_ input: AVAudioPCMBuffer) -> [Float]? {
        let inputFormat = input.format
        let channels = Int(RecordingAudioFormat.channelCount)

        if inputFormat.sampleRate == format.sampleRate,
           inputFormat.channelCount == format.channelCount,
           inputFormat.commonFormat == .pcmFormatFloat32,
           inputFormat.isInterleaved {
            guard let channelData = input.floatChannelData else { return nil }
            let total = Int(input.frameLength) * channels
            return Array(UnsafeBufferPointer(start: channelData[0], count: total))
        }

        if converter == nil || converterInputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: format)
            converterInputFormat = inputFormat
        }
        guard let converter else { return nil }

        let ratio = format.sampleRate / inputFormat.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64) else {
            return nil
        }
        var result: [Float] = []
        result.reserveCapacity(Int(Double(input.frameLength) * ratio) * channels + channels * 64)

        func appendOutput() -> Bool {
            let count = Int(output.frameLength)
            guard count > 0 else { return true }
            guard let channelData = output.floatChannelData else { return false }
            result.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: count * channels))
            return true
        }

        var provided = false
        for _ in 0..<4 {
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return input
            }
            guard status != .error, appendOutput() else { return nil }
            if output.frameLength == 0 { break }
        }
        // Flush the resampler's buffered tail so the output covers the whole
        // input duration; reset afterwards or the next buffer yields nothing.
        var flushError: NSError?
        let flushStatus = converter.convert(to: output, error: &flushError) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        guard flushStatus != .error, appendOutput() else { return nil }
        converter.reset()
        guard !result.isEmpty else { return nil }
        return result
    }
}

// MARK: - Mixer

/// Mixes the system-audio and microphone timelines into one stereo stream.
///
/// Both sources are placed on a shared absolute frame grid derived from their
/// PTS, so small clock/startup differences between the two streams stay in
/// sync for the whole recording. Output is emitted once BOTH live sources have
/// data up to the frame; when one source hasn't delivered for `stallTimeout`
/// it is treated as silent for the moment so the other keeps flowing.
nonisolated final class RecordingAudioMixer {
    enum Source {
        case system
        case microphone
    }

    private let systemEnabled: Bool
    private let microphoneEnabled: Bool
    private let systemConverter: RecordingAudioConverter?
    private let microphoneConverter: RecordingAudioConverter?

    /// Both layers are interleaved stereo Float32 covering the same frame
    /// range starting at `layerStart`; an absent source stays zero.
    private var systemLayer: [Float] = []
    private var microphoneLayer: [Float] = []
    private var layerStart: Int64 = -1
    private var nextEmitFrame: Int64 = -1
    private var systemEnd: Int64 = -1
    private var microphoneEnd: Int64 = -1
    private var systemLastArrival: TimeInterval = 0
    private var microphoneLastArrival: TimeInterval = 0
    private var firstArrival: TimeInterval = 0
    private var hasEmitted = false

    /// How long a lagging source may hold the output back.
    private let stallTimeout: TimeInterval = 0.5

    init(capturesSystemAudio: Bool, capturesMicrophone: Bool) {
        self.systemEnabled = capturesSystemAudio
        self.microphoneEnabled = capturesMicrophone
        self.systemConverter = capturesSystemAudio ? RecordingAudioConverter() : nil
        self.microphoneConverter = capturesMicrophone ? RecordingAudioConverter() : nil
    }

    func ingest(sampleBuffer: CMSampleBuffer, source: Source, now: TimeInterval) {
        guard sampleBuffer.isValid else { return }
        let converter = source == .system ? systemConverter : microphoneConverter
        guard let converted = converter?.convert(sampleBuffer) else { return }
        var startFrame = converted.startFrame
        var samples = converted.samples
        var frames = samples.count / RecordingAudioFormat.channelCount
        guard frames > 0 else { return }

        if firstArrival == 0 { firstArrival = now }
        let endFrame = startFrame + Int64(frames)
        switch source {
        case .system:
            systemLastArrival = now
            systemEnd = max(systemEnd, endFrame)
        case .microphone:
            microphoneLastArrival = now
            microphoneEnd = max(microphoneEnd, endFrame)
        }

        if layerStart < 0 {
            layerStart = startFrame
            nextEmitFrame = startFrame
        }
        if startFrame < layerStart {
            if !hasEmitted {
                // The second source started slightly earlier than the first:
                // shift the whole layer back so nothing is lost.
                let delta = Int(layerStart - startFrame)
                let zeros = [Float](repeating: 0, count: delta * RecordingAudioFormat.channelCount)
                systemLayer.insert(contentsOf: zeros, at: 0)
                microphoneLayer.insert(contentsOf: zeros, at: 0)
                layerStart = startFrame
                nextEmitFrame = startFrame
            } else {
                // Those frames were already emitted; drop the overlap.
                let drop = Int(layerStart - startFrame)
                if drop >= frames { return }
                samples.removeFirst(drop * RecordingAudioFormat.channelCount)
                startFrame += Int64(drop)
                frames -= drop
            }
        }

        let currentEnd = layerStart + Int64(systemLayer.count / RecordingAudioFormat.channelCount)
        if endFrame > currentEnd {
            let extra = Int(endFrame - currentEnd) * RecordingAudioFormat.channelCount
            let zeros = [Float](repeating: 0, count: extra)
            systemLayer.append(contentsOf: zeros)
            microphoneLayer.append(contentsOf: zeros)
        }

        let offset = Int(startFrame - layerStart) * RecordingAudioFormat.channelCount
        switch source {
        case .system:
            systemLayer.replaceSubrange(offset..<(offset + samples.count), with: samples)
        case .microphone:
            microphoneLayer.replaceSubrange(offset..<(offset + samples.count), with: samples)
        }
    }

    /// Emits every frame that is ready to be written. `force` flushes whatever
    /// is still buffered (used when the recording stops).
    func drain(now: TimeInterval, force: Bool) -> [(startFrame: Int64, samples: [Float])] {
        guard layerStart >= 0, nextEmitFrame >= 0 else { return [] }

        let readyEnd: Int64
        if force {
            readyEnd = max(systemEnd, microphoneEnd)
        } else {
            if isExpected(.system, now: now) || isExpected(.microphone, now: now) { return [] }
            let systemLive = isLive(.system, now: now)
            let microphoneLive = isLive(.microphone, now: now)
            switch (systemLive, microphoneLive) {
            case (true, true): readyEnd = min(systemEnd, microphoneEnd)
            case (true, false): readyEnd = systemEnd
            case (false, true): readyEnd = microphoneEnd
            case (false, false): return []
            }
        }

        let channels = RecordingAudioFormat.channelCount
        let availableEnd = layerStart + Int64(systemLayer.count / channels)
        let clampedEnd = min(readyEnd, availableEnd)
        guard clampedEnd > nextEmitFrame else { return [] }

        let startOffset = Int(nextEmitFrame - layerStart) * channels
        let frameCount = Int(clampedEnd - nextEmitFrame)
        let sampleCount = frameCount * channels
        var mixed = [Float](repeating: 0, count: sampleCount)
        for index in 0..<sampleCount {
            let sum = systemLayer[startOffset + index] + microphoneLayer[startOffset + index]
            mixed[index] = min(max(sum, -1), 1)
        }

        let chunk = (startFrame: nextEmitFrame, samples: mixed)
        nextEmitFrame = clampedEnd
        hasEmitted = true

        let consumed = Int(clampedEnd - layerStart) * channels
        if consumed > 0 {
            systemLayer.removeFirst(consumed)
            microphoneLayer.removeFirst(consumed)
            layerStart = clampedEnd
        }
        return [chunk]
    }

    private func isLive(_ source: Source, now: TimeInterval) -> Bool {
        switch source {
        case .system:
            guard systemEnabled, systemEnd >= 0 else { return false }
            return now - systemLastArrival <= stallTimeout
        case .microphone:
            guard microphoneEnabled, microphoneEnd >= 0 else { return false }
            return now - microphoneLastArrival <= stallTimeout
        }
    }

    /// Enabled but hasn't delivered its first buffer yet — hold the other
    /// source briefly so the two start on the same timeline.
    private func isExpected(_ source: Source, now: TimeInterval) -> Bool {
        switch source {
        case .system:
            guard systemEnabled, systemEnd < 0 else { return false }
        case .microphone:
            guard microphoneEnabled, microphoneEnd < 0 else { return false }
        }
        guard firstArrival > 0 else { return false }
        return now - firstArrival <= stallTimeout
    }
}

// MARK: - Buffer construction

nonisolated enum RecordingAudioBuffers {
    static func makeFormatDescription() -> CMAudioFormatDescription? {
        let bytesPerFrame = UInt32(RecordingAudioFormat.channelCount * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: RecordingAudioFormat.sampleRateDouble,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(RecordingAudioFormat.channelCount),
            mBitsPerChannel: 32,
            mReserved: 0)
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                    asbd: &asbd,
                                                    layoutSize: 0,
                                                    layout: nil,
                                                    magicCookieSize: 0,
                                                    magicCookie: nil,
                                                    extensions: nil,
                                                    formatDescriptionOut: &description)
        guard status == noErr else { return nil }
        return description
    }

    static func makeSampleBuffer(startFrame: Int64,
                                 samples: [Float],
                                 formatDescription: CMAudioFormatDescription) -> CMSampleBuffer? {
        let channels = RecordingAudioFormat.channelCount
        let frames = samples.count / channels
        let byteCount = samples.count * MemoryLayout<Float>.size
        guard frames > 0, byteCount > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer)
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let replaceStatus = samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base,
                                                 blockBuffer: blockBuffer,
                                                 offsetIntoDestination: 0,
                                                 dataLength: byteCount)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        let timescale = CMTimeScale(RecordingAudioFormat.sampleRate)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: timescale),
            presentationTimeStamp: CMTime(value: startFrame, timescale: timescale),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault,
                                          dataBuffer: blockBuffer,
                                          dataReady: true,
                                          makeDataReadyCallback: nil,
                                          refcon: nil,
                                          formatDescription: formatDescription,
                                          sampleCount: frames,
                                          sampleTimingEntryCount: 1,
                                          sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0,
                                          sampleSizeArray: nil,
                                          sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    static func outputSettings() -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: RecordingAudioFormat.sampleRateDouble,
            AVNumberOfChannelsKey: RecordingAudioFormat.channelCount,
            AVEncoderBitRateKey: 128_000,
        ]
    }
}
