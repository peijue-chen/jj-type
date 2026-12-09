//
//  GifExporter.swift
//  jj-type
//
//  MP4 → animated GIF with a size budget. GIF frames are sampled at the
//  requested rate and re-encoded at a lower rate / width when the result
//  exceeds the target size, so a long recording cannot produce a 200 MB GIF.
//  nonisolated — runs off the main actor, frame by frame.
//

import AVFoundation
import CoreMedia

nonisolated enum GifExporter {
    struct Options: Sendable {
        var framesPerSecond: Int
        /// 0 = keep the video's width.
        var maxWidth: Int
        /// 0 = auto: ignore the byte budget and shrink to the quality floor.
        var targetBytes: Int
    }

    struct Result: Sendable {
        let url: URL
        let byteCount: Int
        let wasCompressed: Bool
    }

    enum GifExportError: LocalizedError {
        case unreadable
        case noVideoTrack
        case empty
        case encodeFailed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "无法读取录屏文件"
            case .noVideoTrack:
                return "录屏文件中没有视频轨道"
            case .empty:
                return "录屏太短，无法生成 GIF"
            case .encodeFailed:
                return "GIF 编码失败"
            case .writeFailed(let message):
                return "写入 GIF 失败：\(message)"
            }
        }
    }

    /// Fixed targets get at most 4 encode passes; auto mode walks 5 ladder
    /// rungs (see `export`).
    private static let maximumAttempts = 4
    private static let maximumFrames = 600

    static func export(videoURL: URL,
                       outputURL: URL,
                       options: Options) async throws -> Result {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        guard duration.isValid, duration.seconds > 0.05 else {
            throw GifExportError.empty
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw GifExportError.noVideoTrack
        }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let oriented = naturalSize.applying(transform)
        let fullWidth = abs(oriented.width)
        let fullHeight = abs(oriented.height)
        guard fullWidth > 1, fullHeight > 1 else { throw GifExportError.unreadable }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var fps = max(4, min(options.framesPerSecond, 30))
        var baseWidth = options.maxWidth > 0
            ? max(160, min(options.maxWidth, Int(fullWidth.rounded())))
            : Int(fullWidth.rounded())
        // GIFs have no motion prediction; even a tiny MP4 easily yields a larger
        // GIF. Auto mode walks a ladder down to a small budget: the source MP4's
        // own size (so a GIF never comes out larger than its MP4), clamped to
        // [300 KB, 2 MB]. The 300 KB floor is essential: a mostly static clip's
        // MP4 can be a few dozen KB, and a proportional budget would push the
        // ladder to 360 px and destroy the very sharpness the 960 px default
        // exists for — a few hundred KB GIF is fine on its own.
        let autoMinimize = options.targetBytes <= 0
        let sourceBytes = autoMinimize
            ? (try? videoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            : 0
        let comfortBytes = min(2_000_000, max(300_000, sourceBytes))
        var best: Data?
        var attempt = 0

        if autoMinimize {
            let rungs: [(fps: Int, width: Int)] = [
                (fps, baseWidth),
                (min(fps, 12), min(baseWidth, 800)),
                (min(fps, 10), min(baseWidth, 640)),
                (min(fps, 10), min(baseWidth, 480)),
                (min(fps, 8), min(baseWidth, 360)),
            ]
            var seen = Set<Int>()
            for rung in rungs {
                guard seen.insert(rung.fps * 100_000 + rung.width).inserted else { continue }
                attempt += 1
                guard let encoded = try await encode(generator: generator,
                                                     duration: duration,
                                                     fullWidth: fullWidth,
                                                     fullHeight: fullHeight,
                                                     fps: rung.fps,
                                                     width: rung.width) else {
                    throw GifExportError.encodeFailed
                }
                if let current = best {
                    if encoded.count < current.count { best = encoded }
                } else {
                    best = encoded
                }
                if encoded.count <= comfortBytes { break }
            }
        } else {
            while attempt < maximumAttempts {
                attempt += 1
                guard let encoded = try await encode(generator: generator,
                                                     duration: duration,
                                                     fullWidth: fullWidth,
                                                     fullHeight: fullHeight,
                                                     fps: fps,
                                                     width: baseWidth) else {
                    throw GifExportError.encodeFailed
                }
                if let current = best {
                    if encoded.count < current.count { best = encoded }
                } else {
                    best = encoded
                }
                if encoded.count <= options.targetBytes { break }
                guard fps > 8 || baseWidth > 320 else { break }
                // Shrink the frame rate first (keeps proportions), then the width.
                if fps > 8 {
                    fps = max(8, fps / 2)
                } else {
                    baseWidth = max(320, Int(Double(baseWidth) * 0.8))
                }
            }
        }

        guard let data = best else { throw GifExportError.encodeFailed }
        do {
            try data.write(to: outputURL, options: .atomic)
        } catch {
            throw GifExportError.writeFailed(error.localizedDescription)
        }
        return Result(url: outputURL, byteCount: data.count, wasCompressed: attempt > 1)
    }

    // MARK: - Encoding

    private static func encode(generator: AVAssetImageGenerator,
                               duration: CMTime,
                               fullWidth: CGFloat,
                               fullHeight: CGFloat,
                               fps: Int,
                               width: Int) async throws -> Data? {
        let seconds = duration.seconds
        let frameCount = max(2, min(Int((seconds * Double(fps)).rounded()), maximumFrames))
        // Frame count is capped for memory, but the total GIF duration must stay
        // true to the recording: the step already reflects the effective rate.
        let step = seconds / Double(frameCount)
        let scale = CGFloat(width) / fullWidth
        let pixelWidth = max(2, width)
        let pixelHeight = max(2, Int((fullHeight * scale).rounded()))
        // Decode at FULL resolution and let the renderer downscale with high
        // interpolation: AVAssetImageGenerator's own maximumSize averages pixels
        // during decode and visibly blurs text at 640 px.
        generator.maximumSize = .zero

        let palette = await samplePalette(asset: generator.asset, seconds: seconds)
        guard let renderer = GifFrameRenderer(width: pixelWidth, height: pixelHeight) else {
            return nil
        }
        let writer = GifWriter(width: pixelWidth, height: pixelHeight, palette: palette)

        var added = 0
        var pendingDelay = 0
        for index in 0..<frameCount {
            try Task.checkCancellation()
            let time = CMTime(seconds: Double(index) * step, preferredTimescale: 600)
            // Centiseconds from cumulative rounded times, so the frame delays
            // add up to the clip's real duration instead of drifting with a
            // fixed 7 cs per frame at 15 fps.
            let start = Int((Double(index) * step * 100).rounded())
            let end = Int((Double(index + 1) * step * 100).rounded())
            let delayCentiseconds = max(2, end - start)
            do {
                let frame = try await generator.image(at: time).image
                renderer.draw(frame)
                // Frames identical to their predecessor are not written at all;
                // their delay is banked and folded into the PREVIOUS frame's
                // GCE before the next real frame is written. Extending after
                // `addFrame` would stretch the NEW frame instead, showing the
                // change early and then freezing it.
                if pendingDelay > 0 {
                    writer.extendLastDelay(by: pendingDelay)
                    pendingDelay = 0
                }
                if writer.addFrame(pixels: renderer.pixels,
                                   delayCentiseconds: delayCentiseconds) == 0 {
                    pendingDelay += delayCentiseconds
                }
                added += 1
            } catch {
                // A single unreadable timestamp (seek edge) must not kill the
                // whole export; only zero frames is fatal.
                continue
            }
        }
        if pendingDelay > 0 {
            writer.extendLastDelay(by: pendingDelay)
        }
        guard added > 0 else { return nil }
        return writer.finish()
    }

    /// Builds the shared palette from a dozen small preview frames spread over
    /// the clip. One palette for the whole GIF is what makes the transparency
    /// delta work: per-frame palettes would remap unchanged pixels and undo it.
    private static func samplePalette(asset: AVAsset, seconds: Double) async -> GifPalette {
        let sampler = AVAssetImageGenerator(asset: asset)
        sampler.appliesPreferredTrackTransform = true
        sampler.requestedTimeToleranceBefore = .zero
        sampler.requestedTimeToleranceAfter = .zero
        sampler.maximumSize = CGSize(width: 240, height: 240)

        var histogram = GifColorHistogram()
        let sampleCount = 12
        for index in 0..<sampleCount {
            guard !Task.isCancelled else { break }
            let time = CMTime(seconds: seconds * (Double(index) + 0.5) / Double(sampleCount),
                              preferredTimescale: 600)
            guard let image = try? await sampler.image(at: time).image else { continue }
            guard let renderer = GifFrameRenderer(width: image.width,
                                                  height: image.height) else { continue }
            renderer.draw(image)
            let pixelCount = image.width * image.height
            histogram.add(pixels: renderer.pixels,
                          pixelCount: pixelCount,
                          stride: max(1, pixelCount / 8_000))
        }
        return histogram.makePalette(maxColors: 255)
    }
}
