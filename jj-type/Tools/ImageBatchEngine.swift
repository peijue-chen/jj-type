//
//  ImageBatchEngine.swift
//  jj-type
//
//  Batch image processor engine: resize / re-encode / watermark / rename over a
//  list of files. Everything here is `nonisolated` and synchronous so the whole
//  pipeline runs inside ONE `Task.detached`; the UI must never call it on the
//  main actor (a 300-photo batch would freeze the window).
//
//  Decoding rules (each one is a bug class this kind of tool has):
//  - pixels come from `CGImageSourceCreateWithURL` + `CGImageSourceCreateImageAtIndex`,
//    NEVER `NSImage(contentsOfFile:)` (that decodes through AppKit, keeps a
//    cached representation of every bitmap, and re-resamples at point size);
//  - the pixel dimensions shown in the row list are read from
//    `kCGImagePropertyPixelWidth/Height` via `CGImageSourceCopyPropertiesAtIndex`,
//    so a 6000×4000 photo costs a header read instead of a full decode;
//  - EXIF Orientation is ALWAYS baked into the output pixels. Ignoring it
//    silently rotates every phone photo; the correction is an explicit CTM
//    derived from the row/column table in CGImageProperties.h, and the
//    orientation TAG is dropped from the written metadata so a viewer cannot
//    rotate the picture a second time;
//  - HEIC support is probed with `CGImageDestinationCopyTypeIdentifiers()` and
//    falls back to JPEG with a Chinese warning instead of failing the item.
//
//  Privacy: the DEFAULT metadata policy is `.omit` — no source metadata is
//  written at all, so GPS is gone by construction (and the encoder is additionally
//  told `kCGImageMetadataShouldExcludeGPS`). Keeping metadata is an explicit
//  opt-in; `.keepWithoutLocation` retains everything else but drops the GPS
//  block and still sets the exclusion flag.
//
//  Destruction policy: `.overwriteSource` is refused unless the caller passes
//  `allowOverwrite: true` (the window shows a confirmation sheet naming how many
//  files are replaced). Even then the encoder writes a temporary file first and
//  swaps it in, so a failed encode can never truncate the user's original.
//

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Transform model

/// 改尺寸。「按最长边」只缩小不放大（放大只会发糊），「按百分比」允许放大。
nonisolated enum ImageResizePolicy: Sendable, Equatable {
    case keep
    /// 输出图片最长边的像素数（16...30000）。
    case longestEdge(Int)
    /// 相对原始显示尺寸的百分比（5...400，>100 即放大）。
    case percentage(Int)

    var displayName: String {
        switch self {
        case .keep: return "不改变尺寸"
        case .longestEdge(let pixels): return "最长边 \(pixels) px"
        case .percentage(let percent): return "缩放 \(percent)%"
        }
    }
}

/// 可编码的输出格式。`ImageBatchRequest.format` 为 nil 时保持源格式。
nonisolated enum ImageOutputFormat: String, CaseIterable, Sendable {
    case jpeg
    case png
    case heic
    case tiff

    var displayName: String {
        switch self {
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .heic: return "HEIC"
        case .tiff: return "TIFF"
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        case .heic: return "heic"
        case .tiff: return "tiff"
        }
    }

    var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        case .heic: return .heic
        case .tiff: return .tiff
        }
    }

    /// JPEG carries no alpha channel: a transparent PNG flattened onto it would
    /// otherwise keep garbage (usually black) where the pixels were clear.
    var needsOpaqueBackground: Bool { self == .jpeg }

    var isLossy: Bool { self != .png }
}

/// 水印位置（6 选 1）。
nonisolated enum ImageWatermarkPosition: String, CaseIterable, Sendable {
    case topLeft
    case topCenter
    case topRight
    case bottomLeft
    case bottomCenter
    case bottomRight

    var displayName: String {
        switch self {
        case .topLeft: return "左上角"
        case .topCenter: return "上方居中"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomCenter: return "下方居中"
        case .bottomRight: return "右下角"
        }
    }

    var isTop: Bool {
        switch self {
        case .topLeft, .topCenter, .topRight: return true
        case .bottomLeft, .bottomCenter, .bottomRight: return false
        }
    }
}

/// 文字水印。`fontScale` 相对输出图短边，所以同一条设置在缩略图和 4K 原图上
/// 观感一致；空文本等于不加水印。
nonisolated struct ImageWatermark: Sendable, Equatable {
    var text: String
    var position: ImageWatermarkPosition
    /// 字号 = 短边 × fontScale（0.01...0.40）。
    var fontScale: Double
    /// 0.05...1.0。
    var opacity: Double

    static let standard = ImageWatermark(text: "",
                                         position: .bottomRight,
                                         fontScale: 0.05,
                                         opacity: 0.75)

    var isEnabled: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 元数据策略。默认完全省略，因此 GPS 必然被去掉。
nonisolated enum ImageMetadataPolicy: String, CaseIterable, Sendable {
    case omit
    case keepWithoutLocation
    case keepAll

    var displayName: String {
        switch self {
        case .omit: return "不保留（含位置信息）"
        case .keepWithoutLocation: return "保留但去除位置信息"
        case .keepAll: return "全部保留（含位置信息）"
        }
    }

    /// Whether the encoder gets the GPS-exclusion flag.
    var excludesLocation: Bool { self != .keepAll }
}

/// 输出位置策略。
nonisolated enum ImageBatchOutputPolicy: Sendable, Equatable {
    /// 默认：在每个源文件旁边建 `JJType 批处理 <yyyyMMdd-HHmmss>/`。
    case sidecar
    /// 全部写进同一个目录（重名自动追加 " 2"）。
    case directory(URL)
    /// 原地覆盖 —— 必须另有 `allowOverwrite == true` 才会执行。
    case overwriteSource

    var isOverwrite: Bool {
        if case .overwriteSource = self { return true }
        return false
    }
}

/// 一次批处理的完整输入。全字段 Sendable，才能安全进入 `Task.detached`。
nonisolated struct ImageBatchRequest: Sendable {
    /// 待处理的图片文件（目录展开后），默认空数组让调用方能先建一个再填。
    var sources: [URL] = []
    var resize: ImageResizePolicy = .keep
    /// nil = 保持每个文件原本的格式。
    var format: ImageOutputFormat?
    /// 0.05...1.0，仅有损格式生效。
    var quality: Double = 0.85
    var watermark: ImageWatermark?
    /// 例如 `image-{序号}-{原文件名}`；nil / 空 = 沿用源文件名。
    var renameTemplate: String?
    var metadata: ImageMetadataPolicy = .omit
    var output: ImageBatchOutputPolicy = .sidecar
    /// 覆盖模式的显式放行开关（UI 确认框之后才置 true）。
    var allowOverwrite: Bool = false
    /// 目录名与 `{日期}` 用同一时间戳（一次运行只取一次，保证同批同目录）。
    var stampDate: Date = Date()

    /// 是否选中了任何处理方式（全默认时窗口提示用户先选一项，绝不静默空跑）。
    var hasAnyTransform: Bool {
        if resize != .keep { return true }
        if format != nil { return true }
        if watermark?.isEnabled == true { return true }
        if let renameTemplate, !renameTemplate.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        return metadata != .omit
    }
}

// MARK: - Results

nonisolated struct ImageBatchItemResult: Sendable {
    let source: URL
    /// 成功时为写出路径；失败时为 nil。
    let output: URL?
    let inputBytes: Int64
    let outputBytes: Int64
    let succeeded: Bool
    /// 失败原因，或成功时的补充说明（新尺寸 / 新体积），全中文。
    let message: String?
    let warnings: [String]

    var lineText: String {
        let name = source.lastPathComponent
        if succeeded {
            let note = message.map { "（\($0)）" } ?? ""
            return "✓ \(name)\(note)"
        }
        return "✗ \(name)：\(message ?? "处理失败")"
    }
}

nonisolated struct ImageBatchProgress: Sendable {
    let completed: Int
    let total: Int
    let currentName: String
    let doneBytes: Int64
}

nonisolated struct ImageBatchSummary: Sendable {
    let results: [ImageBatchItemResult]
    let cancelled: Bool
    /// 计划处理的文件数（可能大于 results.count —— 取消时后面没有结果）。
    let total: Int

    var succeeded: Int { results.filter(\.succeeded).count }
    var failed: Int { results.filter { !$0.succeeded }.count }
    var inputBytes: Int64 { results.reduce(0) { $0 + $1.inputBytes } }
    var outputBytes: Int64 { results.reduce(0) { $0 + $1.outputBytes } }

    /// 节省百分比：正数 = 变小，负数 = 变大。
    var savedPercent: Double {
        guard inputBytes > 0 else { return 0 }
        return (Double(inputBytes - outputBytes) / Double(inputBytes)) * 100
    }

    var firstOutputDirectory: URL? {
        results.first(where: \.succeeded)?.output?.deletingLastPathComponent()
    }

    var failedResults: [ImageBatchItemResult] { results.filter { !$0.succeeded } }
    var warningLines: [String] { results.flatMap(\.warnings) }

    /// 中文结果摘要，直接进 UI 的状态行。
    var resultText: String {
        var parts: [String] = [cancelled
            ? "已取消 · 完成 \(succeeded) / \(total)"
            : "处理完成 \(succeeded) / \(total)"]
        if failed > 0 { parts.append("失败 \(failed)") }
        if succeeded > 0 {
            let saved = savedPercent
            let delta = saved >= 0
                ? String(format: "节省 %.1f%%", saved)
                : String(format: "增大 %.1f%%", -saved)
            parts.append("\(ImageBatchFormat.bytes(inputBytes)) → \(ImageBatchFormat.bytes(outputBytes))（\(delta)）")
        }
        let warnings = warningLines.count
        if warnings > 0 { parts.append("提示 \(warnings) 条") }
        return parts.joined(separator: " · ")
    }
}

/// 取消令牌：`concurrentPerform` 的工作线程不保证继承 Task 局部状态，
/// 所以除了 `Task.isCancelled` 还要看这个显式标志。
nonisolated final class ImageBatchCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flagged = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flagged
    }

    func set() {
        lock.lock()
        flagged = true
        lock.unlock()
    }
}

// MARK: - Formatting / discovery / preview helpers

nonisolated enum ImageBatchFormat {
    static func bytes(_ value: Int64) -> String {
        if value >= 1_073_741_824 {
            return String(format: "%.2f GB", Double(value) / 1_073_741_824)
        }
        if value >= 1_048_576 {
            return String(format: "%.1f MB", Double(value) / 1_048_576)
        }
        if value >= 1024 {
            return String(format: "%.0f KB", Double(value) / 1024)
        }
        return "\(max(0, value)) B"
    }

    static func pixels(_ width: Int, _ height: Int) -> String {
        guard width > 0, height > 0 else { return "尺寸未知" }
        return "\(width)×\(height)"
    }
}

nonisolated struct ImageBatchSourceInfo: Sendable {
    let url: URL
    /// 显示尺寸（方向已修正），0 = 读不到。
    let width: Int
    let height: Int
    let bytes: Int64
    let readable: Bool
    /// 不可读时的中文原因。
    let note: String?
}

nonisolated enum ImageBatchDiscovery {
    /// Extensions ImageIO can decode on macOS 14. Anything else is reported as
    /// 「非图片文件」 up front instead of failing per file after a real decode.
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "heic", "heif", "tif", "tiff",
        "gif", "bmp", "webp", "jp2", "ico", "dng", "cr2", "nef", "arw",
    ]

    static func isImageFile(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Expands folders into their images. MUST run off the main actor: a photo
    /// folder easily holds tens of thousands of entries.
    static func expand(urls: [URL], recursive: Bool) -> (files: [URL], ignored: Int) {
        var files: [URL] = []
        var seen = Set<String>()
        var ignored = 0
        let fm = FileManager.default

        func append(_ url: URL) {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { return }
            files.append(standardized)
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                ignored += 1
                continue
            }
            if !isDirectory.boolValue {
                if isImageFile(url), fm.isReadableFile(atPath: url.path) {
                    append(url)
                } else {
                    ignored += 1
                }
                continue
            }
            let before = files.count
            if recursive {
                guard let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in true }
                ) else {
                    ignored += 1
                    continue
                }
                // The enumerator hands back NSURL, never String — an `as? String`
                // cast here silently produces an empty list.
                for case let child as URL in enumerator where isImageFile(child) {
                    append(child)
                }
            } else {
                let children = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles])) ?? []
                for child in children where isImageFile(child) {
                    append(child)
                }
            }
            // An imageless folder is worth counting: 「添加了 0 张图片」 alone
            // would leave the user guessing whether the drop even registered.
            if files.count == before { ignored += 1 }
        }
        return (files, ignored)
    }

    /// Header-only probe that fills the row list — no pixel decode.
    static func inspect(_ url: URL) -> ImageBatchSourceInfo {
        let fm = FileManager.default
        let bytes = fileSize(of: url)
        guard fm.fileExists(atPath: url.path) else {
            return ImageBatchSourceInfo(url: url, width: 0, height: 0, bytes: 0,
                                        readable: false, note: "文件已不存在")
        }
        guard fm.isReadableFile(atPath: url.path) else {
            return ImageBatchSourceInfo(url: url, width: 0, height: 0, bytes: bytes,
                                        readable: false, note: "没有读取权限")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                                                      [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            return ImageBatchSourceInfo(url: url, width: 0, height: 0, bytes: bytes,
                                        readable: false, note: "无法解析为图片")
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let storedWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let storedHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = orientation(from: props,
                                      storedWidth: storedWidth,
                                      storedHeight: storedHeight)
        let display = displaySize(width: storedWidth, height: storedHeight, orientation: orientation)
        return ImageBatchSourceInfo(url: url,
                                    width: display.width,
                                    height: display.height,
                                    bytes: bytes,
                                    readable: display.width > 0 && display.height > 0,
                                    note: display.width > 0 ? nil : "读不到图片尺寸")
    }

    static func fileSize(of url: URL) -> Int64 {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return 0
        }
        return Int64(size)
    }

    /// EXIF orientation, defaulting to `.up`. Square images still carry rotation or
    /// mirroring; normalising a 90/270° tag away made them export sideways.
    static func orientation(from properties: [CFString: Any],
                            storedWidth: Int,
                            storedHeight: Int) -> CGImagePropertyOrientation {
        guard let number = properties[kCGImagePropertyOrientation] as? NSNumber,
              let value = CGImagePropertyOrientation(rawValue: number.uint32Value) else {
            return .up
        }
        return value
    }

    /// Display dimensions after the orientation is baked in — what the user
    /// actually sees in Preview, and what every size calculation uses.
    static func displaySize(width: Int, height: Int,
                            orientation: CGImagePropertyOrientation) -> (width: Int, height: Int) {
        switch orientation {
        case .leftMirrored, .right, .rightMirrored, .left:
            return (height, width)
        default:
            return (width, height)
        }
    }

    /// ImageIO thumbnail for the row list. `kCGImageSourceThumbnailMaxPixelSize`
    /// makes the decoder downsample during decode, so a 24 MB photo costs
    /// milliseconds instead of a full bitmap.
    static func thumbnail(at url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                                                      [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixel),
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Bakes EXIF orientation in, so a row never shows a sideways
            // thumbnail for a file the engine outputs upright.
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

// MARK: - Engine

nonisolated enum ImageBatchEngine {

    /// ≤4 concurrent items: beyond that the disk thrashes and every worker
    /// holds a full RGBA bitmap (a 6000×4000 frame is ~92 MB).
    static let maxConcurrentItems = 4

    static let sidecarFolderPrefix = "JJType 批处理 "

    private static var decodeOptions: [CFString: Any] {
        // No decode cache: four big images in flight would otherwise hold their
        // bitmaps twice (ImageIO's cache + ours).
        [kCGImageSourceShouldCache: false]
    }

    // MARK: Entry point

    /// Runs the whole batch synchronously. Call this inside `Task.detached`.
    static func process(_ request: ImageBatchRequest,
                        cancel: ImageBatchCancelFlag,
                        progress: @escaping @Sendable (ImageBatchProgress) -> Void) -> ImageBatchSummary {
        let sources = request.sources
        let total = sources.count
        let emitter = ImageBatchProgressEmitter(total: total, handler: progress)

        guard total > 0 else {
            emitter.finish(current: "")
            return ImageBatchSummary(results: [], cancelled: false, total: 0)
        }

        if let blocker = validate(request) {
            let results = sources.map {
                ImageBatchItemResult(source: $0, output: nil, inputBytes: 0, outputBytes: 0,
                                     succeeded: false, message: blocker, warnings: [])
            }
            emitter.finish(current: "")
            return ImageBatchSummary(results: results, cancelled: false, total: total)
        }

        let plan = ImageBatchRunPlan(request: request)
        var results = [ImageBatchItemResult?](repeating: nil, count: total)
        let lock = NSLock()
        let workers = min(maxConcurrentItems, total)

        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var index = worker
            while index < total {
                if cancel.isSet || Task.isCancelled { break }
                let url = sources[index]
                let name = url.lastPathComponent
                var result: ImageBatchItemResult?
                // One pool per file: the decoded bitmaps are CF objects and must
                // not pile up until the whole batch finishes.
                autoreleasepool {
                    result = processOne(url: url, index: index, total: total,
                                        request: request, plan: plan, cancel: cancel)
                }
                lock.lock()
                results[index] = result
                lock.unlock()
                emitter.bump(name: name, bytes: result?.outputBytes ?? 0)
                index += workers
            }
        }

        let cancelled = cancel.isSet || Task.isCancelled
        var ordered: [ImageBatchItemResult] = []
        ordered.reserveCapacity(total)
        for (index, url) in sources.enumerated() {
            if let result = results[index] {
                ordered.append(result)
            } else if cancelled {
                ordered.append(ImageBatchItemResult(source: url, output: nil, inputBytes: 0,
                                                    outputBytes: 0, succeeded: false,
                                                    message: "已取消", warnings: []))
            }
        }
        emitter.finish(current: "")
        return ImageBatchSummary(results: ordered, cancelled: cancelled, total: total)
    }

    /// Chinese blocker message, nil when the request is executable.
    static func validate(_ request: ImageBatchRequest) -> String? {
        if request.sources.isEmpty { return "请先添加要处理的图片" }
        if !request.hasAnyTransform {
            return "未选择任何处理方式（尺寸 / 格式 / 水印 / 重命名），请先设置其中一项"
        }
        if request.output.isOverwrite && !request.allowOverwrite {
            return "覆盖原文件需要先确认，任务已拒绝执行"
        }
        if case .directory(let directory) = request.output {
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                return "输出位置不是文件夹：\(directory.lastPathComponent)"
            }
            if directory.path == "/" {
                return "不能把整个磁盘作为输出目录"
            }
            // A missing directory is fine (created on demand) as long as its
            // parent accepts writes.
            if !fm.fileExists(atPath: directory.path),
               !fm.isWritableFile(atPath: directory.deletingLastPathComponent().path) {
                return "输出目录不可写：\(directory.deletingLastPathComponent().path)"
            }
            if fm.fileExists(atPath: directory.path), !fm.isWritableFile(atPath: directory.path) {
                return "输出目录不可写：\(directory.path)"
            }
        }
        return nil
    }

    /// Probed once per run. `CGImageDestinationCopyTypeIdentifiers()` is the
    /// documented way to ask ImageIO which containers it can WRITE; HEIC is
    /// missing on older systems and on some stripped installs.
    static func heicEncoderAvailable() -> Bool {
        let identifiers = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return identifiers.contains(UTType.heic.identifier)
    }

    static func sidecarFolderName(date: Date) -> String {
        sidecarFolderPrefix + timestampFormatter().string(from: date)
    }

    private static func timestampFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }

    // MARK: Per-file pipeline

    private static func processOne(url: URL,
                                   index: Int,
                                   total: Int,
                                   request: ImageBatchRequest,
                                   plan: ImageBatchRunPlan,
                                   cancel: ImageBatchCancelFlag) -> ImageBatchItemResult {
        func failure(_ message: String, inputBytes: Int64 = 0) -> ImageBatchItemResult {
            ImageBatchItemResult(source: url, output: nil, inputBytes: inputBytes,
                                 outputBytes: 0, succeeded: false, message: message, warnings: [])
        }
        if cancel.isSet || Task.isCancelled { return failure("已取消") }

        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return failure("文件已不存在") }
        let inputBytes = ImageBatchDiscovery.fileSize(of: url)
        guard fm.isReadableFile(atPath: url.path) else { return failure("没有读取权限") }

        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, decodeOptions as CFDictionary),
              CGImageSourceGetCount(imageSource) > 0 else {
            return failure("无法识别的图片格式，或文件已损坏")
        }

        let properties = (CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]) ?? [:]
        let storedWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let storedHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = ImageBatchDiscovery.orientation(from: properties,
                                                          storedWidth: storedWidth,
                                                          storedHeight: storedHeight)
        let display = ImageBatchDiscovery.displaySize(width: storedWidth,
                                                      height: storedHeight,
                                                      orientation: orientation)
        guard display.width > 0, display.height > 0 else { return failure("读不到图片尺寸") }

        var warnings: [String] = []
        if CGImageSourceGetCount(imageSource) > 1 {
            warnings.append("动图仅处理第一帧")
        }

        // Format: the explicit choice wins, otherwise the source's own when
        // ImageIO can encode it, else PNG (lossless, keeps alpha).
        var format = request.format ?? sourceFormat(of: imageSource)
        if format == .heic, !plan.heicSupported {
            warnings.append("此系统不支持 HEIC 编码，已改用 JPEG")
            format = .jpeg
        }

        let target = targetSize(display: display, resize: request.resize)
        let watermark = (request.watermark?.isEnabled ?? false) ? request.watermark : nil

        guard let destinationURL = destination(for: url, index: index, total: total,
                                              request: request, plan: plan, format: format) else {
            return failure("无法创建输出目录，或目标文件与本批其它文件/已有文件冲突（已避免覆盖无关文件）",
                           inputBytes: inputBytes)
        }

        // Overwrite goes through a staging file in the same directory so a
        // mid-write failure leaves the original untouched.
        let stagingURL = request.output.isOverwrite
            ? destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).jjtype-staging.\(format.fileExtension)")
            : destinationURL

        let outputImage: CGImage?
        if target.width == display.width, target.height == display.height,
           orientation == .up, watermark == nil, !format.needsOpaqueBackground {
            // Nothing touches the pixels AND the format has no opaque background
            // requirement: hand the decoded image straight to the encoder. JPEG must
            // still go through render() so transparent pixels flatten onto white.
            outputImage = CGImageSourceCreateImageAtIndex(imageSource, 0, decodeOptions as CFDictionary)
        } else {
            guard let decoded = CGImageSourceCreateImageAtIndex(imageSource, 0, decodeOptions as CFDictionary)
            else { return failure("图片解码失败") }
            outputImage = render(base: decoded,
                                 storedWidth: storedWidth > 0 ? storedWidth : decoded.width,
                                 storedHeight: storedHeight > 0 ? storedHeight : decoded.height,
                                 orientation: orientation,
                                 targetWidth: target.width,
                                 targetHeight: target.height,
                                 watermark: watermark,
                                 opaque: format.needsOpaqueBackground)
        }
        guard let pixels = outputImage else {
            if request.output.isOverwrite { try? fm.removeItem(at: stagingURL) }
            return failure("生成输出位图失败", inputBytes: inputBytes)
        }
        if cancel.isSet || Task.isCancelled {
            if request.output.isOverwrite { try? fm.removeItem(at: stagingURL) }
            return failure("已取消", inputBytes: inputBytes)
        }

        guard writeImage(pixels,
                         to: stagingURL,
                         format: format,
                         quality: request.quality,
                         metadataProperties: plan.metadataProperties(for: properties, policy: request.metadata),
                         excludesLocation: request.metadata.excludesLocation) else {
            if request.output.isOverwrite { try? fm.removeItem(at: stagingURL) }
            return failure("图片编码写入失败（磁盘空间不足或目录不可写）", inputBytes: inputBytes)
        }

        if request.output.isOverwrite {
            if destinationURL.standardizedFileURL.path == url.standardizedFileURL.path {
                guard swapStaging(stagingURL, into: destinationURL, fm: fm) else {
                    return failure("覆盖原文件失败，请检查文件是否被占用", inputBytes: inputBytes)
                }
            } else {
                // The format changed the extension, so "覆盖原文件" means the old
                // file is replaced by the new one — say so, never silently. The
                // new file must land FIRST: removing the original before the
                // staging swap succeeds would destroy the user's only copy.
                guard swapStaging(stagingURL, into: destinationURL, fm: fm) else {
                    return failure("写出 \(destinationURL.lastPathComponent) 失败，原文件未被修改",
                                   inputBytes: inputBytes)
                }
                warnings.append("格式已变更：已写出 \(destinationURL.lastPathComponent) 并删除 \(url.lastPathComponent)")
                do {
                    try fm.removeItem(at: url)
                } catch {
                    warnings.append("旧文件 \(url.lastPathComponent) 未能删除：\(error.localizedDescription)")
                }
            }
        }

        let outputBytes = ImageBatchDiscovery.fileSize(of: destinationURL)
        if cancel.isSet || Task.isCancelled {
            return ImageBatchItemResult(source: url, output: destinationURL,
                                        inputBytes: inputBytes, outputBytes: outputBytes,
                                        succeeded: false, message: "已取消（文件已写出）",
                                        warnings: warnings)
        }
        return ImageBatchItemResult(
            source: url, output: destinationURL,
            inputBytes: inputBytes, outputBytes: outputBytes,
            succeeded: true,
            message: "\(ImageBatchFormat.pixels(target.width, target.height)) · \(ImageBatchFormat.bytes(outputBytes))",
            warnings: warnings)
    }

    /// Staging → final swap: `replaceItem` first (atomic rename), manual
    /// remove+move as the documented fallback for locked read-only originals.
    private static func swapStaging(_ staging: URL, into target: URL, fm: FileManager) -> Bool {
        if fm.fileExists(atPath: target.path) {
            do {
                var displaced: NSURL?
                try fm.replaceItem(at: target, withItemAt: staging,
                                   backupItemName: nil, options: [],
                                   resultingItemURL: &displaced)
                return true
            } catch {
                do {
                    try fm.removeItem(at: target)
                } catch {
                    try? fm.removeItem(at: staging)
                    return false
                }
            }
        }
        do {
            try fm.moveItem(at: staging, to: target)
            return true
        } catch {
            try? fm.removeItem(at: staging)
            return false
        }
    }

    // MARK: Geometry

    private static func targetSize(display: (width: Int, height: Int),
                                   resize: ImageResizePolicy) -> (width: Int, height: Int) {
        let width = display.width
        let height = display.height
        switch resize {
        case .keep:
            return (width, height)
        case .longestEdge(let pixels):
            let longest = max(width, height)
            guard pixels > 0, longest > pixels else { return (width, height) }
            return scaled(width, height, factor: Double(pixels) / Double(longest))
        case .percentage(let percent):
            guard percent > 0, percent != 100 else { return (width, height) }
            return scaled(width, height, factor: Double(percent) / 100)
        }
    }

    private static func scaled(_ width: Int, _ height: Int,
                               factor: Double) -> (width: Int, height: Int) {
        (max(1, Int((Double(width) * factor).rounded())),
         max(1, Int((Double(height) * factor).rounded())))
    }

    /// Bakes EXIF orientation + the resize factor + the watermark into ONE
    /// bitmap pass, so the overlay the user sees and the exported file cannot
    /// diverge.
    ///
    /// Context convention (the same one GifEncoder relies on): a plain
    /// `draw(image, in: rect)` puts the image's row 0 at the memory top, i.e.
    /// stored point (x, y) with y down lands at user space (x, sh - y) in the
    /// y-up context. The matrices below map that intermediate user point to the
    /// destination user point for each EXIF orientation, derived from the
    /// "0th row / 0th column" definitions in CGImageProperties.h:
    ///
    ///   up            → (x, y)                        display  = sw × sh
    ///   upMirrored    → (sw - x, y)      horizontal flip
    ///   down          → (sw - x, sh - y) 180°
    ///   downMirrored  → (x, sh - y)      vertical flip
    ///   leftMirrored  → (y, x)           transpose       display = sh × sw
    ///   right         → (sh - y, x)      90° CW          display = sh × sw
    ///   rightMirrored → (sh - y, sw - x) transverse      display = sh × sw
    ///   left          → (y, sw - x)      90° CCW         display = sh × sw
    private static func render(base: CGImage,
                               storedWidth: Int,
                               storedHeight: Int,
                               orientation: CGImagePropertyOrientation,
                               targetWidth: Int,
                               targetHeight: Int,
                               watermark: ImageWatermark?,
                               opaque: Bool) -> CGImage? {
        let sw = CGFloat(max(1, storedWidth))
        let sh = CGFloat(max(1, storedHeight))
        let tw = CGFloat(max(1, targetWidth))
        let th = CGFloat(max(1, targetHeight))

        guard let context = makeContext(width: Int(tw), height: Int(th), base: base) else { return nil }
        if opaque {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: tw, height: th))
        }
        context.interpolationQuality = .high
        context.setShouldAntialias(true)

        let display = ImageBatchDiscovery.displaySize(width: Int(sw), height: Int(sh),
                                                      orientation: orientation)
        let scaleX = display.width > 0 ? tw / CGFloat(display.width) : 1
        let scaleY = display.height > 0 ? th / CGFloat(display.height) : 1
        let scale = min(scaleX, scaleY)
        guard scale.isFinite, scale > 0 else { return nil }

        context.saveGState()
        context.concatenate(orientationMatrix(orientation, sw: sw, sh: sh, scale: scale))
        context.draw(base, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        context.restoreGState()

        if let watermark {
            drawWatermark(watermark, in: context, width: tw, height: th)
        }
        return context.makeImage()
    }

    /// See the derivation in `render`. `sw`/`sh` are the STORED pixel size and
    /// `scale` folds the resize factor into the same matrix.
    private static func orientationMatrix(_ orientation: CGImagePropertyOrientation,
                                          sw: CGFloat,
                                          sh: CGFloat,
                                          scale: CGFloat) -> CGAffineTransform {
        let base: CGAffineTransform
        switch orientation {
        case .up:
            base = .identity
        case .upMirrored:
            base = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: sw, ty: 0)
        case .down:
            base = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: sw, ty: sh)
        case .downMirrored:
            base = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: sh)
        case .leftMirrored:
            base = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: sh, ty: sw)
        case .right:
            base = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: sw)
        case .rightMirrored:
            base = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left:
            base = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: sh, ty: 0)
        @unknown default:
            base = .identity
        }
        return CGAffineTransform(a: base.a * scale, b: base.b * scale,
                                 c: base.c * scale, d: base.d * scale,
                                 tx: base.tx * scale, ty: base.ty * scale)
    }

    private static func makeContext(width: Int, height: Int, base: CGImage) -> CGContext? {
        guard width > 0, height > 0, width <= 30_000, height <= 30_000 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)
            ?? base.colorSpace
            ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(data: nil,
                         width: width,
                         height: height,
                         bitsPerComponent: 8,
                         bytesPerRow: 0,
                         space: space,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    // MARK: Watermark

    /// CoreText (not AppKit): the engine runs off the main actor, and
    /// `CTFontCreateUIFontForLanguage` yields the system font WITH CJK fallback
    /// without ever touching NSFont / NSStringDrawing.
    private static func drawWatermark(_ watermark: ImageWatermark,
                                      in context: CGContext,
                                      width: CGFloat,
                                      height: CGFloat) {
        let text = watermark.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard width > 24, height > 24, !text.isEmpty else { return }
        let minSide = min(width, height)
        var fontSize = max(6, minSide * CGFloat(min(0.40, max(0.01, watermark.fontScale))))
        let margin = max(4, minSide * 0.03)
        let opacity = CGFloat(min(1.0, max(0.05, watermark.opacity)))

        guard let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil) else { return }
        var line = makeWatermarkLine(text, font: font)
        var lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        // Never let the caption eat the whole frame: shrink until it fits.
        let usable = width - margin * 2
        if lineWidth > usable, lineWidth > 0 {
            fontSize = max(5, fontSize * usable / lineWidth)
            if let shrunk = CTFontCreateUIFontForLanguage(.system, fontSize, nil) {
                line = makeWatermarkLine(text, font: shrunk)
                lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            }
        }
        guard lineWidth > 0 else { return }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)

        let x: CGFloat
        switch watermark.position {
        case .topLeft, .bottomLeft:
            x = margin
        case .topCenter, .bottomCenter:
            x = max(margin, (width - lineWidth) / 2)
        case .topRight, .bottomRight:
            x = max(margin, width - lineWidth - margin)
        }
        // y-up context: the baseline sits `ascent` under the top edge and
        // `descent` above the bottom one.
        let y = watermark.position.isTop ? height - margin - ascent : margin + descent

        context.saveGState()
        context.setAlpha(opacity)
        // A soft dark shadow keeps white text readable over a bright sky.
        context.setShadow(offset: CGSize(width: 0, height: -max(1, fontSize * 0.04)),
                          blur: max(1, fontSize * 0.12),
                          color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.6))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func makeWatermarkLine(_ text: String, font: CTFont) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
            NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String):
                CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    // MARK: Naming / destinations

    private static func destination(for source: URL,
                                    index: Int,
                                    total: Int,
                                    request: ImageBatchRequest,
                                    plan: ImageBatchRunPlan,
                                    format: ImageOutputFormat) -> URL? {
        let fm = FileManager.default
        let parent = source.deletingLastPathComponent()
        // Overwrite keeps the file's own name: renaming into the same folder
        // would leave the original orphaned next to its "replacement".
        let name = plan.outputName(source: source, index: index, total: total,
                                   format: format,
                                   template: request.renameTemplate,
                                   keepSourceName: request.output.isOverwrite)

        switch request.output {
        case .overwriteSource:
            let url = parent.appendingPathComponent(name)
            // A format change changes the extension (photo.png → photo.jpg). If that
            // destination already exists and is not the source file itself, it is an
            // unrelated file: never overwrite it silently under "覆盖原文件".
            if url.standardizedFileURL.path != source.standardizedFileURL.path,
               fm.fileExists(atPath: url.path) {
                return nil
            }
            guard plan.claim(url.path) else { return nil }
            return url

        case .directory(let directory):
            if !fm.fileExists(atPath: directory.path) {
                do {
                    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                } catch {
                    return nil
                }
            }
            return uniqueURL(in: directory, named: name, plan: plan, fm: fm)

        case .sidecar:
            let folder = parent.appendingPathComponent(plan.folderName, isDirectory: true)
            if !fm.fileExists(atPath: folder.path) {
                do {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                } catch {
                    return nil
                }
            }
            return uniqueURL(in: folder, named: name, plan: plan, fm: fm)
        }
    }

    /// Never clobbers a file the user did not ask to replace:
    /// `name.png` → `name 2.png` → `name 3.png`.
    private static func uniqueURL(in directory: URL, named fileName: String,
                                  plan: ImageBatchRunPlan, fm: FileManager) -> URL? {
        let ext = (fileName as NSString).pathExtension
        let stem = (fileName as NSString).deletingPathExtension
        for attempt in 0..<500 {
            let candidate = attempt == 0
                ? fileName
                : (ext.isEmpty ? "\(stem) \(attempt + 1)" : "\(stem) \(attempt + 1).\(ext)")
            let url = directory.appendingPathComponent(candidate)
            guard plan.claim(url.path) else { continue }
            if !fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    // MARK: Encoding

    /// "Keep the source format" resolved against what this encoder can write.
    private static func sourceFormat(of imageSource: CGImageSource) -> ImageOutputFormat {
        guard let type = CGImageSourceGetType(imageSource) else { return .png }
        let identifier = type as String
        let utType = UTType(identifier)
        if utType?.conforms(to: .jpeg) == true { return .jpeg }
        if utType?.conforms(to: .png) == true { return .png }
        if utType?.conforms(to: .heic) == true || identifier.contains("heic")
            || identifier.contains("heif") {
            return .heic
        }
        if utType?.conforms(to: .tiff) == true { return .tiff }
        // GIF / BMP / WebP / RAW have no guaranteed encoder here; PNG keeps the
        // alpha channel and loses nothing.
        return .png
    }

    /// Returns false on failure. TIFF gets LZW so a batch of TIFFs does not
    /// explode in size; a rejected property simply falls through to the second,
    /// minimal attempt instead of failing the file.
    @discardableResult
    private static func writeImage(_ image: CGImage,
                                   to url: URL,
                                   format: ImageOutputFormat,
                                   quality: Double,
                                   metadataProperties: [CFString: Any]?,
                                   excludesLocation: Bool) -> Bool {
        let clamped = min(1.0, max(0.05, quality))
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: clamped]
        if excludesLocation {
            options[kCGImageMetadataShouldExcludeGPS] = true
        }
        if format == .tiff {
            options[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5]
        }
        if encode(image, to: url, format: format, options: options,
                  properties: metadataProperties) {
            return true
        }
        guard options.count > 1 || metadataProperties != nil else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        try? FileManager.default.removeItem(at: url)
        var minimal: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: clamped]
        if excludesLocation { minimal[kCGImageMetadataShouldExcludeGPS] = true }
        guard encode(image, to: url, format: format, options: minimal, properties: nil) else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }

    private static func encode(_ image: CGImage,
                               to url: URL,
                               format: ImageOutputFormat,
                               options: [CFString: Any],
                               properties: [CFString: Any]?) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL,
                                                               format.utType.identifier as CFString,
                                                               1, nil) else { return false }
        // SetProperties feeds ImageIO the same dictionary shape
        // CGImageSourceCopyPropertiesAtIndex returned, minus what we baked in.
        if let properties, !properties.isEmpty {
            CGImageDestinationSetProperties(destination, properties as CFDictionary)
        }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

// MARK: - Per-run plan

/// Per-run state: shared folder name, encoder capability and the name registry
/// that stops two sources landing on one path. A CLASS on purpose — up to 4
/// workers consult the same instance, so the registry must be shared rather
/// than copied (a value type here would give every thread its own set and the
/// collision guard would silently do nothing).
/// Date strings are precomputed once because `DateFormatter` is not safe to use
/// concurrently and every file in one run shares the same timestamp anyway.
nonisolated private final class ImageBatchRunPlan: @unchecked Sendable {
    let folderName: String
    let heicSupported: Bool
    let dateString: String
    let timeString: String
    private let lock = NSLock()
    private var claimed = Set<String>()

    init(request: ImageBatchRequest) {
        folderName = ImageBatchEngine.sidecarFolderName(date: request.stampDate)
        heicSupported = ImageBatchEngine.heicEncoderAvailable()
        dateString = ImageBatchRunPlan.formatted(request.stampDate, as: "yyyyMMdd")
        timeString = ImageBatchRunPlan.formatted(request.stampDate, as: "HHmmss")
    }

    private static func formatted(_ date: Date, as pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    /// Reserve a destination path for this run. First caller wins.
    func claim(_ path: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return claimed.insert(path).inserted
    }

    func outputName(source: URL, index: Int, total: Int,
                    format: ImageOutputFormat,
                    template: String?, keepSourceName: Bool) -> String {
        let stem = source.deletingPathExtension().lastPathComponent
        let base = keepSourceName
            ? stem
            : apply(template: template, stem: stem, index: index, total: total)
        return "\(Self.sanitize(base)).\(format.fileExtension)"
    }

    private func apply(template: String?, stem: String, index: Int, total: Int) -> String {
        guard let template, !template.trimmingCharacters(in: .whitespaces).isEmpty else {
            return stem
        }
        let width = max(2, String(total).count)
        let number = String(format: "%0\(width)d", index + 1)
        let safeStem = Self.sanitize(stem)
        var output = template
        output = output.replacingOccurrences(of: "{序号}", with: number)
        output = output.replacingOccurrences(of: "{index}", with: number, options: .caseInsensitive)
        output = output.replacingOccurrences(of: "{原文件名}", with: safeStem)
        output = output.replacingOccurrences(of: "{name}", with: safeStem, options: .caseInsensitive)
        output = output.replacingOccurrences(of: "{日期}", with: dateString)
        output = output.replacingOccurrences(of: "{date}", with: dateString, options: .caseInsensitive)
        output = output.replacingOccurrences(of: "{时间}", with: timeString)
        output = output.replacingOccurrences(of: "{time}", with: timeString, options: .caseInsensitive)
        // An unrecognised {token} stays visible — a typo must never eat the
        // user's filename silently.
        let result = Self.sanitize(output)
        return result.isEmpty ? "image-\(number)" : result
    }

    /// `/` would create paths, `:` is a Finder separator, a leading `.`
    /// hides the file, control characters are unusable.
    static func sanitize(_ raw: String) -> String {
        var value = raw
        for banned in ["/", ":", "\\", "\n", "\t", "\r"] {
            value = value.replacingOccurrences(of: banned, with: "-")
        }
        while value.hasPrefix(".") || value.hasPrefix(" ") {
            value.removeFirst()
        }
        value = value.trimmingCharacters(in: .whitespaces)
        if value.count > 120 {
            value = String(value.prefix(120))
        }
        return value
    }

    /// Source properties, stripped of everything the re-encode already baked
    /// in (orientation, stored size) and of GPS when requested.
    func metadataProperties(for source: [CFString: Any],
                            policy: ImageMetadataPolicy) -> [CFString: Any]? {
        switch policy {
        case .omit:
            return nil
        case .keepWithoutLocation, .keepAll:
            var copy = source
            copy.removeValue(forKey: kCGImagePropertyOrientation)
            copy.removeValue(forKey: kCGImagePropertyPixelWidth)
            copy.removeValue(forKey: kCGImagePropertyPixelHeight)
            if policy == .keepWithoutLocation {
                copy.removeValue(forKey: kCGImagePropertyGPSDictionary)
            }
            return copy.isEmpty ? nil : copy
        }
    }
}

// MARK: - Throttled progress (CleanerScanner's emitter pattern)

/// Lock-guarded because up to 4 workers report from different threads at once.
/// Emission is capped at 10 Hz so a fast batch cannot flood the main actor.
nonisolated private final class ImageBatchProgressEmitter: @unchecked Sendable {
    private let handler: @Sendable (ImageBatchProgress) -> Void
    private let lock = NSLock()
    private let total: Int
    private var lastEmit = Date.distantPast
    private var completed = 0
    private var bytes: Int64 = 0

    init(total: Int, handler: @escaping @Sendable (ImageBatchProgress) -> Void) {
        self.total = total
        self.handler = handler
    }

    func bump(name: String, bytes delta: Int64) {
        lock.lock()
        completed += 1
        bytes += delta
        let now = Date()
        // Always report the last item: a throttled tail would leave the UI bar
        // parked at 99 %.
        let shouldEmit = now.timeIntervalSince(lastEmit) >= 0.1 || completed >= total
        if shouldEmit { lastEmit = now }
        let snapshot = (completed, bytes)
        lock.unlock()
        guard shouldEmit else { return }
        handler(ImageBatchProgress(completed: snapshot.0, total: total,
                                   currentName: name, doneBytes: snapshot.1))
    }

    func finish(current: String) {
        lock.lock()
        let snapshot = (completed, bytes)
        lock.unlock()
        handler(ImageBatchProgress(completed: snapshot.0, total: total,
                                   currentName: current, doneBytes: snapshot.1))
    }
}
