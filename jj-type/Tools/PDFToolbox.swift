//
//  PDFToolbox.swift
//  jj-type
//
//  PDF engine for the 工具箱 window: merge, split (page range or one file per
//  page), text extraction, page→image export, rotation, page deletion and
//  metadata inspection.
//
//  Everything is synchronous and `nonisolated`, so the controller runs it
//  inside `Task.detached`. PDFKit carries no main-actor annotation, and page
//  rendering goes through a CGContext we own — never NSImage + lockFocus,
//  which is main-only. Nothing in this file touches the main actor or AppKit.
//
//  House rules (same contract as CleanerScanner): progress is throttled to
//  ~10 Hz, `Task.isCancelled` is checked in every loop, and every failure
//  comes back as a Chinese message instead of an exception reaching the UI.
//

import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - Value types
//
// Declared at file scope with an explicit `nonisolated` (the `nonisolated enum
// CaptureFormat` shape). Under SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor that
// keeps the types AND their synthesized Codable/Sendable conformances usable
// from inside a detached task.

/// Image format for 页面转图片.
nonisolated enum PDFImageFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg

    var title: String { self == .png ? "PNG" : "JPEG" }
    var fileExtension: String { self == .png ? "png" : "jpg" }
    var utType: UTType { self == .png ? .png : .jpeg }
}

/// One operation of the toolbox — one case per user-facing command.
nonisolated enum PDFToolOperation: String, Codable, CaseIterable, Sendable {
    case merge
    case splitByRange
    case splitEveryPage
    case extractText
    case renderImages
    case rotate
    case deletePages
    case inspect

    /// Short label for the segmented picker.
    var segmentTitle: String {
        switch self {
        case .merge: return "合并"
        case .splitByRange: return "按范围拆分"
        case .splitEveryPage: return "逐页拆分"
        case .extractText: return "提取文字"
        case .renderImages: return "转为图片"
        case .rotate: return "旋转页面"
        case .deletePages: return "删除页面"
        case .inspect: return "查看信息"
        }
    }

    /// What the operation does, shown as the card hint.
    var explanation: String {
        switch self {
        case .merge:
            return "按左侧列表顺序把多个 PDF 合成一个新文件，原文件不变。"
        case .splitByRange:
            return "按页范围拆分成多个文件，每段一个文件，例如 1-3,5,8- 会输出三个 PDF。"
        case .splitEveryPage:
            return "把每一页单独存成一个 PDF 文件。"
        case .extractText:
            return "按页顺序提取文字层并保留换行，输出 .txt 文件。"
        case .renderImages:
            return "把页面渲染成图片，逐页输出到以源文件命名的子目录。"
        case .rotate:
            return "把指定页面按角度旋转（在原角度上叠加），输出新文件。"
        case .deletePages:
            return "删除指定页面并保留其余页面，输出新文件（不会改动源文件）。"
        case .inspect:
            return "读取页数、页面尺寸、加密状态与标题/作者等元数据，不生成文件。"
        }
    }

    var usesPageRange: Bool {
        switch self {
        case .splitByRange, .extractText, .renderImages, .rotate, .deletePages: return true
        case .merge, .splitEveryPage, .inspect: return false
        }
    }

    /// Only 删除页面 needs a non-empty range; elsewhere blank means 全部页.
    var pageRangeIsRequired: Bool { self == .deletePages }

    var usesImageOptions: Bool { self == .renderImages }
    var usesRotation: Bool { self == .rotate }
    var usesOutputName: Bool { self == .merge }
    var needsMultipleInputs: Bool { self == .merge }
    var writesFiles: Bool { self != .inspect }

    var primaryTitle: String { self == .inspect ? "读取信息" : "执行" }
}

/// Per-operation options. Persisted (never carries a password).
nonisolated struct PDFToolOptions: Codable, Equatable, Sendable {
    var pageRange: String = ""
    var imageFormat: PDFImageFormat = .png
    var imageScale: Int = 2
    var rotationDegrees: Int = 90
    /// Output base name for 合并; blank falls back to 「合并后的 PDF」.
    var mergedName: String = ""

    static let allowedScales: [Int] = [1, 2, 3]
    static let allowedRotations: [Int] = [90, 180, 270]

    init() {}

    /// Hand-written decoder with `decodeIfPresent` for every key (the NetWatch
    /// lesson): a synthesized decoder treats each key as required, so an older
    /// payload missing one field would fail and silently reset every option.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pageRange = try container.decodeIfPresent(String.self, forKey: .pageRange) ?? ""
        imageFormat = try container.decodeIfPresent(PDFImageFormat.self, forKey: .imageFormat) ?? .png
        imageScale = try container.decodeIfPresent(Int.self, forKey: .imageScale) ?? 2
        rotationDegrees = try container.decodeIfPresent(Int.self, forKey: .rotationDegrees) ?? 90
        mergedName = try container.decodeIfPresent(String.self, forKey: .mergedName) ?? ""
        if !Self.allowedScales.contains(imageScale) { imageScale = 2 }
        if !Self.allowedRotations.contains(rotationDegrees) { rotationDegrees = 90 }
    }

    private enum CodingKeys: String, CodingKey {
        case pageRange, imageFormat, imageScale, rotationDegrees, mergedName
    }
}

/// Throttled progress tick: completion 0...1 plus a Chinese step description.
nonisolated struct PDFToolProgress: Sendable {
    var fraction: Double
    var step: String
}

/// What one PDF file looks like to the UI (list rows + 查看信息 result).
nonisolated struct PDFToolFileReport: Codable, Sendable {
    var path: String
    var fileName: String
    var pageCount: Int = 0
    var byteSize: Int64 = 0
    var encrypted: Bool = false
    /// Encrypted AND the supplied password did not open it.
    var needsPassword: Bool = false
    /// False when the sampled pages carry no text layer (likely a scan).
    var hasTextLayer: Bool = true
    var title: String = ""
    var author: String = ""
    var uniformPageSizes: Bool = true
    var pageWidth: Double = 0
    var pageHeight: Double = 0
    /// Chinese one-liner when the file could not be read at all.
    var failure: String = ""

    var isUsable: Bool { failure.isEmpty && !needsPassword }
}

/// Successful work product: files, extracted text, per-file reports, notes.
nonisolated struct PDFToolResult: Sendable {
    var outputs: [URL] = []
    var text: String = ""
    var reports: [PDFToolFileReport] = []
    /// Chinese warnings that are not failures (scanned pages, skipped files).
    var notes: [String] = []
}

/// Terminal state of one run — the only thing the engine hands back.
nonisolated struct PDFToolOutcome: Sendable {
    var result: PDFToolResult?
    var error: String?
    var cancelled: Bool
}

/// Engine failure carrying a ready-to-display Chinese message.
nonisolated enum PDFFailure: Error {
    case message(String)

    /// Case payloads are not properties — the engine reads failures through
    /// this accessor instead of `failure.message`.
    var text: String {
        switch self {
        case .message(let value): return value
        }
    }
}

/// A page opened for the duration of one operation.
nonisolated private struct PDFLoadedDocument {
    let url: URL
    let document: PDFDocument
}

// MARK: - Engine

nonisolated enum PDFToolbox {
    typealias Operation = PDFToolOperation
    typealias Options = PDFToolOptions
    typealias Progress = PDFToolProgress
    typealias Result = PDFToolResult
    typealias Outcome = PDFToolOutcome
    typealias Report = PDFToolFileReport
    typealias ImageFormat = PDFImageFormat

    /// Pages whose text layer is sampled while listing files (a 2 000-page
    /// PDF must not cost 2 000 text extractions just to draw a row).
    private static let textSampleLimit = 6
    /// Pages measured when deciding 页面尺寸是否一致.
    private static let sizeSampleLimit = 400

    // MARK: Public entry point

    /// Runs one operation. Never throws: the outcome carries the Chinese error.
    static func run(operation: Operation,
                    inputs: [URL],
                    outputDirectory: URL,
                    options: Options,
                    passwords: [String: String],
                    progress: @escaping @Sendable (Progress) -> Void) -> Outcome {
        let emitter = PDFProgressEmitter(handler: progress)
        var output = PDFToolResult()
        do {
            try execute(operation: operation,
                        inputs: inputs,
                        outputDirectory: outputDirectory,
                        options: options,
                        passwords: passwords,
                        emitter: emitter,
                        output: &output)
            emitter.set(fraction: 1, step: "完成")
            emitter.finish()
            return PDFToolOutcome(result: output, error: nil, cancelled: Task.isCancelled)
        } catch is CancellationError {
            emitter.finish()
            return PDFToolOutcome(result: output, error: nil, cancelled: true)
        } catch let failure as PDFFailure {
            emitter.finish()
            let partial = output.outputs.isEmpty ? nil : output
            return PDFToolOutcome(result: partial, error: failure.text, cancelled: false)
        } catch {
            emitter.finish()
            let description = (error as NSError).localizedDescription
            return PDFToolOutcome(result: nil,
                                  error: "操作失败：\(description.isEmpty ? "未知错误" : description)",
                                  cancelled: false)
        }
    }

    /// Read-only pass used by the input list (page count / size / lock state).
    static func describe(urls: [URL], passwords: [String: String]) -> [Report] {
        urls.map { report(for: $0, passwords: passwords) }
    }

    /// Flattens a mixed list of PDFs and folders into PDF files (folders are
    /// walked recursively, hidden entries and packages skipped, capped).
    static func pdfURLs(expanding urls: [URL], limit: Int = 400) -> [URL] {
        let manager = FileManager.default
        var seen = Set<String>()
        var collected: [URL] = []
        for url in urls {
            if Task.isCancelled { break }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            let candidates: [URL] = isDirectory.boolValue ? pdfFiles(in: url, limit: limit) : [url]
            for candidate in candidates {
                guard candidate.pathExtension.lowercased() == "pdf" else { continue }
                guard collected.count < limit else { break }
                guard seen.insert(candidate.standardizedFileURL.path).inserted else { continue }
                collected.append(candidate.standardizedFileURL)
            }
        }
        return collected
    }

    /// 「与源文件同目录下的 JJType PDF <yyyyMMdd-HHmmss>/」.
    static func defaultOutputDirectory(for inputs: [URL], now: Date = Date()) -> URL {
        let manager = FileManager.default
        // Explicitly typed: this SDK also exposes `deletingLastPathComponent` as a
        // method, so an un-annotated optional chain plus `??` infers `T` as a
        // function type and the fallback chain fails to unify.
        let firstParent: URL? = inputs.first.map { $0.deletingLastPathComponent() }
        let parent = firstParent
            ?? manager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let fallback = manager.isWritableFile(atPath: parent.path) ? parent : manager.homeDirectoryForCurrentUser
        return fallback
            .appendingPathComponent("JJType PDF \(timestamp(now))", isDirectory: true)
    }

    /// Parses "1-3, 5, 8-" into 0-based page indices; nil means malformed.
    static func pageIndices(_ text: String, pageCount: Int) -> [Int]? {
        guard pageCount > 0 else { return nil }
        guard let groups = try? rangeGroups(from: text, pageCount: pageCount) else { return nil }
        return Array(Set(groups.flatMap { group in group.indices })).sorted()
    }

    // MARK: Dispatch

    private static func execute(operation: Operation,
                               inputs: [URL],
                               outputDirectory: URL,
                               options: Options,
                               passwords: [String: String],
                               emitter: PDFProgressEmitter,
                               output: inout PDFToolResult) throws {
        guard !inputs.isEmpty else {
            throw PDFFailure.message("请先添加至少一个 PDF 文件（可拖入文件或文件夹）。")
        }
        if operation.needsMultipleInputs, inputs.count < 2 {
            throw PDFFailure.message("合并需要至少两个 PDF 文件，当前只有 \(inputs.count) 个。")
        }

        if operation == .inspect {
            for (index, url) in inputs.enumerated() {
                try checkCancelled()
                emitter.set(fraction: Double(index) / Double(max(inputs.count, 1)),
                            step: "正在读取「\(url.lastPathComponent)」")
                output.reports.append(report(for: url, passwords: passwords))
            }
            return
        }

        let directory = try preparedDirectory(outputDirectory)
        let loaded = try loadAll(inputs, passwords: passwords, emitter: emitter)
        output.reports = loaded.map { report(for: $0.url, document: $0.document) }

        switch operation {
        case .merge:
            try merge(loaded, into: directory, options: options, emitter: emitter, output: &output)
        case .splitByRange:
            try split(loaded, into: directory, options: options, everyPage: false,
                      emitter: emitter, output: &output)
        case .splitEveryPage:
            try split(loaded, into: directory, options: options, everyPage: true,
                      emitter: emitter, output: &output)
        case .extractText:
            try extractText(loaded, into: directory, options: options, emitter: emitter, output: &output)
        case .renderImages:
            try renderImages(loaded, into: directory, options: options, emitter: emitter, output: &output)
        case .rotate:
            try rotate(loaded, into: directory, options: options, emitter: emitter, output: &output)
        case .deletePages:
            try deletePages(loaded, into: directory, options: options, emitter: emitter, output: &output)
        case .inspect:
            break  // handled above
        }
    }

    // MARK: Operations

    private static func merge(_ loaded: [PDFLoadedDocument],
                              into directory: URL,
                              options: Options,
                              emitter: PDFProgressEmitter,
                              output: inout PDFToolResult) throws {
        let total = loaded.reduce(0) { $0 + $1.document.pageCount }
        guard total > 0 else { throw PDFFailure.message("待合并的 PDF 里没有任何页面。") }
        let document = PDFDocument()
        var done = 0
        for item in loaded {
            try checkCancelled()
            let pageCount = item.document.pageCount
            for index in 0..<pageCount {
                if Task.isCancelled { throw CancellationError() }
                if let page = item.document.page(at: index),
                   let copy = page.copy() as? PDFPage {
                    document.insert(copy, at: document.pageCount)
                }
                done += 1
                if done == total || done % 8 == 0 {
                    emitter.set(fraction: Double(done) / Double(total),
                                step: "正在合并第 \(done)/\(total) 页")
                }
            }
        }
        let name = sanitized(options.mergedName, fallback: "合并后的 PDF")
        let url = uniqueURL(in: directory, baseName: name, ext: "pdf")
        guard document.write(to: url) else {
            throw PDFFailure.message("写入「\(url.lastPathComponent)」失败，输出目录可能不可写或文件受保护。")
        }
        output.outputs.append(url)
    }

    private static func split(_ loaded: [PDFLoadedDocument],
                              into directory: URL,
                              options: Options,
                              everyPage: Bool,
                              emitter: PDFProgressEmitter,
                              output: inout PDFToolResult) throws {
        var jobs: [(source: URL, document: PDFDocument, label: String, indices: [Int])] = []
        for item in loaded {
            try checkCancelled()
            let pageCount = item.document.pageCount
            if everyPage {
                for index in 0..<pageCount {
                    jobs.append((item.url, item.document, "第\(index + 1)页", [index]))
                }
            } else if options.pageRange.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // UI hint says blank means all pages; keep one output per source.
                jobs.append((item.url, item.document, "全部", Array(0..<pageCount)))
            } else {
                for group in try rangeGroups(from: options.pageRange, pageCount: pageCount) {
                    jobs.append((item.url, item.document, group.label, group.indices))
                }
            }
        }
        guard !jobs.isEmpty else {
            throw PDFFailure.message("没有可拆分的页面，请检查文件或页范围。")
        }
        for (position, job) in jobs.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            let document = PDFDocument()
            for index in job.indices {
                if let page = job.document.page(at: index),
                   let copy = page.copy() as? PDFPage {
                    document.insert(copy, at: document.pageCount)
                }
            }
            guard document.pageCount > 0 else { continue }
            let base = "\(job.source.deletingPathExtension().lastPathComponent) \(job.label)"
            let url = uniqueURL(in: directory, baseName: base, ext: "pdf")
            guard document.write(to: url) else {
                throw PDFFailure.message("写入「\(url.lastPathComponent)」失败。")
            }
            output.outputs.append(url)
            emitter.set(fraction: Double(position + 1) / Double(jobs.count),
                        step: "正在拆分第 \(position + 1)/\(jobs.count) 个文件")
        }
    }

    private static func extractText(_ loaded: [PDFLoadedDocument],
                                    into directory: URL,
                                    options: Options,
                                    emitter: PDFProgressEmitter,
                                    output: inout PDFToolResult) throws {
        for (fileIndex, item) in loaded.enumerated() {
            try checkCancelled()
            let document = item.document
            let indices = try selectedIndices(options.pageRange, pageCount: document.pageCount)
            guard !indices.isEmpty else {
                output.notes.append("「\(item.url.lastPathComponent)」没有命中任何页面，已跳过。")
                continue
            }
            var chunks: [String] = []
            var blankPages = 0
            for (offset, index) in indices.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                let raw = document.page(at: index)?.string ?? ""
                let pageText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if pageText.isEmpty {
                    blankPages += 1
                } else {
                    chunks.append(pageText)
                }
                if offset == indices.count - 1 || offset % 5 == 0 {
                    emitter.set(fraction: (Double(fileIndex) + Double(offset + 1) / Double(indices.count))
                                    / Double(max(loaded.count, 1)),
                                step: "正在提取「\(item.url.lastPathComponent)」第 \(index + 1) 页文字")
                }
            }
            let joined = chunks.joined(separator: "\n\n")
            if joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output.notes.append("「\(item.url.lastPathComponent)」没有文字层，无法提取文字——"
                                    + "这个 PDF 可能是扫描件（纯图片），请先用截图 OCR 或专门的 OCR 工具识别。")
                continue
            }
            if blankPages > 0 {
                output.notes.append("「\(item.url.lastPathComponent)」有 \(blankPages) 页没有文字层"
                                    + "（这些页可能是扫描图像）。")
            }
            let url = uniqueURL(in: directory,
                                baseName: item.url.deletingPathExtension().lastPathComponent,
                                ext: "txt")
            do {
                try joined.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                throw PDFFailure.message("写入文字文件失败：\(error.localizedDescription)")
            }
            output.outputs.append(url)
            // The inline text preview only makes sense for a single file.
            if loaded.count == 1 { output.text = joined }
        }
    }

    private static func renderImages(_ loaded: [PDFLoadedDocument],
                                     into directory: URL,
                                     options: Options,
                                     emitter: PDFProgressEmitter,
                                     output: inout PDFToolResult) throws {
        let format = options.imageFormat
        let scale = max(1, min(options.imageScale, 6))
        for (fileIndex, item) in loaded.enumerated() {
            try checkCancelled()
            let document = item.document
            let indices = try selectedIndices(options.pageRange, pageCount: document.pageCount)
            guard !indices.isEmpty else {
                output.notes.append("「\(item.url.lastPathComponent)」没有命中任何页面，已跳过。")
                continue
            }
            // One subfolder per source file: 300 loose images in the shared
            // root is unreadable, and two sources both named 第1页 would clash.
            let folder = uniqueDirectory(in: directory,
                                         baseName: "\(item.url.deletingPathExtension().lastPathComponent) 图片")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                throw PDFFailure.message("无法创建图片目录：\(error.localizedDescription)")
            }
            let width = max(2, String(document.pageCount).count)
            for (offset, index) in indices.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                guard let page = document.page(at: index) else {
                    output.notes.append("「\(item.url.lastPathComponent)」第 \(index + 1) 页不存在，已跳过。")
                    continue
                }
                guard let image = render(page, scale: scale) else {
                    // One unreadable page must not abort the batch — the module's
                    // rule is per-item failure notes (a 300-page export used to die
                    // at page 7 and leave the user with nothing).
                    output.notes.append("「\(item.url.lastPathComponent)」第 \(index + 1) 页渲染失败"
                                        + "（页面尺寸异常或内容损坏），已跳过。")
                    continue
                }
                let padded = String(format: "%0\(width)d", index + 1)
                let fileURL = folder.appendingPathComponent("第\(padded)页.\(format.fileExtension)")
                try write(image, to: fileURL, format: format)
                output.outputs.append(fileURL)
                emitter.set(fraction: (Double(fileIndex) + Double(offset + 1) / Double(indices.count))
                                / Double(max(loaded.count, 1)),
                            step: "正在导出第 \(offset + 1)/\(indices.count) 页图片")
            }
        }
    }

    private static func rotate(_ loaded: [PDFLoadedDocument],
                               into directory: URL,
                               options: Options,
                               emitter: PDFProgressEmitter,
                               output: inout PDFToolResult) throws {
        let delta = Options.allowedRotations.contains(options.rotationDegrees)
            ? options.rotationDegrees : 90
        for (fileIndex, item) in loaded.enumerated() {
            try checkCancelled()
            let document = item.document
            let indices = try selectedIndices(options.pageRange, pageCount: document.pageCount)
            guard !indices.isEmpty else {
                output.notes.append("「\(item.url.lastPathComponent)」没有命中任何页面，已跳过。")
                continue
            }
            for (offset, index) in indices.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                guard let page = document.page(at: index) else { continue }
                page.rotation = normalizeRotation(page.rotation + delta)
                emitter.set(fraction: (Double(fileIndex) + Double(offset + 1) / Double(indices.count))
                                / Double(max(loaded.count, 1)),
                            step: "正在旋转第 \(index + 1) 页")
            }
            let url = uniqueURL(in: directory,
                                baseName: "\(item.url.deletingPathExtension().lastPathComponent) 已旋转",
                                ext: "pdf")
            guard document.write(to: url) else {
                throw PDFFailure.message("写入「\(url.lastPathComponent)」失败，"
                                         + "该 PDF 可能限制了修改权限。")
            }
            output.outputs.append(url)
        }
    }

    private static func deletePages(_ loaded: [PDFLoadedDocument],
                                    into directory: URL,
                                    options: Options,
                                    emitter: PDFProgressEmitter,
                                    output: inout PDFToolResult) throws {
        for (fileIndex, item) in loaded.enumerated() {
            try checkCancelled()
            let document = item.document
            let pageCount = document.pageCount
            let doomed = Set(try selectedIndices(options.pageRange, pageCount: pageCount))
            guard !doomed.isEmpty else {
                throw PDFFailure.message("请先填写要删除的页范围，例如 1-3 或 5。")
            }
            guard doomed.count < pageCount else {
                throw PDFFailure.message("不能删除全部页面（「\(item.url.lastPathComponent)」共 \(pageCount) 页）。")
            }
            let rebuilt = PDFDocument()
            for index in 0..<pageCount {
                if Task.isCancelled { throw CancellationError() }
                guard !doomed.contains(index) else { continue }
                if let page = document.page(at: index),
                   let copy = page.copy() as? PDFPage {
                    rebuilt.insert(copy, at: rebuilt.pageCount)
                }
                emitter.set(fraction: (Double(fileIndex) + Double(index + 1) / Double(max(pageCount, 1)))
                                / Double(max(loaded.count, 1)),
                            step: "正在保留第 \(index + 1)/\(pageCount) 页")
            }
            guard rebuilt.pageCount > 0 else {
                throw PDFFailure.message("删除后没有剩余页面。")
            }
            let url = uniqueURL(in: directory,
                                baseName: "\(item.url.deletingPathExtension().lastPathComponent) 已删除\(doomed.count)页",
                                ext: "pdf")
            guard rebuilt.write(to: url) else {
                throw PDFFailure.message("写入「\(url.lastPathComponent)」失败。")
            }
            output.outputs.append(url)
        }
    }

    // MARK: Opening files

    private static func loadAll(_ urls: [URL],
                                passwords: [String: String],
                                emitter: PDFProgressEmitter) throws -> [PDFLoadedDocument] {
        var loaded: [PDFLoadedDocument] = []
        for (index, url) in urls.enumerated() {
            try checkCancelled()
            emitter.set(fraction: Double(index) / Double(max(urls.count, 1)),
                        step: "正在打开「\(url.lastPathComponent)」")
            loaded.append(PDFLoadedDocument(url: url, document: try open(url, passwords: passwords)))
        }
        return loaded
    }

    /// Opens a PDF, applying the in-memory password when one was supplied.
    /// `PDFDocument(url:)` hands back nil for a locked file, so the encrypted
    /// probe goes through CoreGraphics, which still reads the flag.
    static func open(_ url: URL, passwords: [String: String]) throws -> PDFDocument {
        let password = passwords[url.standardizedFileURL.path] ?? passwords[url.path] ?? ""
        if let document = PDFDocument(url: url) {
            if document.isLocked {
                if !password.isEmpty, document.unlock(withPassword: password) { return document }
                if document.unlock(withPassword: "") { return document }
                throw PDFFailure.message("「\(url.lastPathComponent)」已加密，请填写密码后再处理。")
            }
            return document
        }
        if let data = try? Data(contentsOf: url), let document = PDFDocument(data: data) {
            if !document.isLocked { return document }
            if !password.isEmpty, document.unlock(withPassword: password) { return document }
        }
        if let cgDocument = CGPDFDocument(url as CFURL), cgDocument.isEncrypted {
            throw PDFFailure.message("「\(url.lastPathComponent)」已加密，请填写密码后再处理。")
        }
        throw PDFFailure.message("无法读取「\(url.lastPathComponent)」，文件可能已损坏或不是 PDF。")
    }

    // MARK: Reports

    static func report(for url: URL, passwords: [String: String]) -> Report {
        guard let document = try? open(url, passwords: passwords) else {
            var report = Report(path: url.standardizedFileURL.path, fileName: url.lastPathComponent)
            report.byteSize = fileSize(url)
            if let cgDocument = CGPDFDocument(url as CFURL) {
                report.encrypted = cgDocument.isEncrypted
            }
            if report.encrypted {
                report.needsPassword = true
                report.failure = "已加密"
            } else {
                report.failure = "无法读取"
            }
            return report
        }
        return report(for: url, document: document)
    }

    private static func report(for url: URL, document: PDFDocument) -> Report {
        var report = Report(path: url.standardizedFileURL.path, fileName: url.lastPathComponent)
        report.byteSize = fileSize(url)
        report.pageCount = document.pageCount
        report.encrypted = document.isEncrypted
        report.title = attribute(document, ["Title"])
        report.author = attribute(document, ["Author"])
        // CoreGraphics reports the flag even when the user password already
        // unlocked the document, which is what the 已加密 badge needs.
        if let cgDocument = CGPDFDocument(url as CFURL) { report.encrypted = cgDocument.isEncrypted }

        let sizes = measuredSizes(document)
        let first = sizes.first
        if let first {
            report.pageWidth = Double(first.width)
            report.pageHeight = Double(first.height)
        }
        report.uniformPageSizes = sizes.count <= 1 || sizes.allSatisfy {
            abs($0.width - (first?.width ?? $0.width)) < 0.5
                && abs($0.height - (first?.height ?? $0.height)) < 0.5
        }
        report.hasTextLayer = hasTextLayer(document)
        return report
    }

    /// Samples a handful of pages spread over the document.
    private static func hasTextLayer(_ document: PDFDocument) -> Bool {
        let pageCount = document.pageCount
        guard pageCount > 0 else { return false }
        let step = max(1, pageCount / textSampleLimit)
        var index = 0
        while index < pageCount {
            if Task.isCancelled { return true }
            if let text = document.page(at: index)?.string,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            index += step
        }
        return false
    }

    private static func measuredSizes(_ document: PDFDocument) -> [CGSize] {
        var sizes: [CGSize] = []
        let limit = min(document.pageCount, sizeSampleLimit)
        for index in 0..<limit {
            if Task.isCancelled { break }
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width > 0, bounds.height > 0 else { continue }
            sizes.append(CGSize(width: bounds.width.rounded(), height: bounds.height.rounded()))
        }
        return sizes
    }

    /// Metadata lookup by PDF attribute name. Keys are matched case-insensitively
    /// against whatever `documentAttributes` actually hands back, so no reliance
    /// on how the string-enum constants get imported.
    static func attribute(_ document: PDFDocument, _ names: [String]) -> String {
        guard let attributes = document.documentAttributes else { return "" }
        for (key, value) in attributes {
            let name = "\(key)"
            guard names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                continue
            }
            if let string = value as? String,
               !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return string.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let numbers = value as? [String] { return numbers.joined(separator: "、") }
            if let number = value as? NSNumber { return number.stringValue }
        }
        return ""
    }

    // MARK: Page ranges

    /// Blank range means every page; otherwise parse the expression.
    static func selectedIndices(_ text: String, pageCount: Int) throws -> [Int] {
        guard pageCount > 0 else { return [] }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Array(0..<pageCount)
        }
        let groups = try rangeGroups(from: text, pageCount: pageCount)
        return Array(Set(groups.flatMap { group in group.indices })).sorted()
    }

    /// Parses "1-3,5, 8-" into labelled page groups. Open ends ("8-") run to the
    /// last page, and a leading "-" or a non-numeric side is a Chinese error.
    private static func rangeGroups(from text: String, pageCount: Int)
        throws -> [(label: String, indices: [Int])] {
        var groups: [(label: String, indices: [Int])] = []
        for rawToken in text.split(separator: ",") {
            // String (not Substring): replacingOccurrences is a String API.
            let token = String(rawToken)
                .replacingOccurrences(of: "..", with: "-")
                .replacingOccurrences(of: "~", with: "-")
                .trimmingCharacters(in: .whitespaces)
            if token.isEmpty { continue }
            let invalid = PDFFailure.message("页范围「\(token)」写法不正确，请使用 1-3,5,8- 这样的格式。")
            if let dash = token.firstIndex(of: "-") {
                let startText = String(token[token.startIndex..<dash])
                    .trimmingCharacters(in: .whitespaces)
                let endText = String(token[token.index(after: dash)...])
                    .trimmingCharacters(in: .whitespaces)
                guard let start = Int(startText), start >= 1 else { throw invalid }
                let end: Int
                if endText.isEmpty {
                    end = pageCount
                } else {
                    guard let parsed = Int(endText), parsed >= 1 else { throw invalid }
                    end = parsed
                }
                guard start <= pageCount else {
                    throw PDFFailure.message("页范围「\(token)」超出范围：该 PDF 只有 \(pageCount) 页。")
                }
                let upper = min(end, pageCount)
                guard start <= upper else {
                    throw PDFFailure.message("页范围「\(token)」的起始页大于结束页。")
                }
                groups.append(("第\(start)-\(upper)页", Array((start - 1)..<upper)))
            } else {
                guard let value = Int(token), value >= 1, value <= pageCount else { throw invalid }
                groups.append(("第\(value)页", [value - 1]))
            }
        }
        guard !groups.isEmpty else {
            throw PDFFailure.message("页范围为空，请使用 1-3,5,8- 这样的格式。")
        }
        return groups
    }

    // MARK: Rendering

    /// Renders one page into a bitmap context we own. The canvas follows the
    /// footprint that `draw(with:to:)` actually paints: `transform(for:)` is the
    /// documented "rotates and offsets" transform for the page's /Rotate, so a
    /// 90/270 page gets swapped dimensions and a corrected origin instead of a
    /// clipped quarter.
    static func render(_ page: PDFPage, scale: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let transform = page.transform(for: .mediaBox)
        let drawn = bounds.applying(transform)
        let footprint = drawn.width > 0 && drawn.height > 0 ? drawn : bounds
        let factor = CGFloat(max(1, min(scale, 6)))
        let width = Int((footprint.width * factor).rounded(.up))
        let height = Int((footprint.height * factor).rounded(.up))
        guard width > 0, height > 0, width <= 20_000, height <= 20_000 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        // PDF has no page background: JPEG needs an opaque fill, and a transparent
        // PNG reads as a broken export when the viewer shows it on black.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.scaleBy(x: factor, y: factor)
        context.translateBy(x: -footprint.minX, y: -footprint.minY)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    private static func write(_ image: CGImage, to url: URL, format: PDFImageFormat) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, format.utType.identifier as CFString, 1, nil) else {
            throw PDFFailure.message("无法编码图片：\(url.lastPathComponent)")
        }
        var properties: [CFString: Any] = [:]
        if format == .jpeg { properties[kCGImageDestinationLossyCompressionQuality] = 0.92 }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw PDFFailure.message("图片写入失败：\(url.lastPathComponent)")
        }
    }

    // MARK: Filesystem helpers

    private static func preparedDirectory(_ url: URL) throws -> URL {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PDFFailure.message("无法创建输出目录「\(url.path)」：\(error.localizedDescription)")
        }
        guard manager.isWritableFile(atPath: url.path) else {
            throw PDFFailure.message("输出目录不可写：\(url.path)")
        }
        return url
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return Int64(size)
    }

    private static func pdfFiles(in directory: URL, limit: Int) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else { return [] }
        var found: [URL] = []
        // The enumerator yields NSURL, not String — casting each element to URL
        // is what makes folder drops work at all.
        for case let child as URL in enumerator {
            if Task.isCancelled || found.count >= limit { break }
            guard child.pathExtension.lowercased() == "pdf" else { continue }
            found.append(child.standardizedFileURL)
        }
        return found
    }

    static func uniqueURL(in directory: URL, baseName: String, ext: String) -> URL {
        let name = sanitized(baseName, fallback: "PDF")
        var candidate = directory.appendingPathComponent("\(name).\(ext)")
        var attempt = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name) \(attempt).\(ext)")
            attempt += 1
            if attempt > 200 { break }
        }
        return candidate
    }

    private static func uniqueDirectory(in directory: URL, baseName: String) -> URL {
        let name = sanitized(baseName, fallback: "图片")
        var candidate = directory.appendingPathComponent(name, isDirectory: true)
        var attempt = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name) \(attempt)", isDirectory: true)
            attempt += 1
            if attempt > 200 { break }
        }
        return candidate
    }

    /// Strips path separators and control characters from a user-typed name.
    static func sanitized(_ raw: String, fallback: String) -> String {
        let trimmed = raw
            .components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        return String(trimmed.prefix(80))
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private static func normalizeRotation(_ value: Int) -> Int {
        let folded = value % 360
        return folded < 0 ? folded + 360 : folded
    }

    private static func checkCancelled() throws {
        if Task.isCancelled { throw CancellationError() }
    }
}

// MARK: - Progress emitter

/// Throttles engine progress to ~10 Hz so a 2 000-page export cannot flood the
/// main queue with UI updates. State is lock-guarded because the emitter is
/// shared by the worker and any future fan-out.
nonisolated private final class PDFProgressEmitter: @unchecked Sendable {
    private let handler: @Sendable (PDFToolProgress) -> Void
    private let lock = NSLock()
    private var lastEmit = Date.distantPast
    private var fraction: Double = 0
    private var step: String = ""

    init(handler: @escaping @Sendable (PDFToolProgress) -> Void) {
        self.handler = handler
    }

    func set(fraction: Double, step: String) {
        lock.lock()
        self.fraction = min(max(fraction, 0), 1)
        self.step = step
        let now = Date()
        guard now.timeIntervalSince(lastEmit) >= 0.1 else {
            lock.unlock()
            return
        }
        lastEmit = now
        let payload = PDFToolProgress(fraction: self.fraction, step: step)
        lock.unlock()
        handler(payload)
    }

    /// Always delivers the final value, throttle or not.
    func finish() {
        lock.lock()
        let payload = PDFToolProgress(fraction: fraction, step: step)
        lock.unlock()
        handler(payload)
    }
}
