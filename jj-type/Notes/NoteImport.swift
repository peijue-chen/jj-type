//
//  NoteImport.swift
//  jj-type
//
//  Reading other people's note files INTO 笔记: `.md` / `.txt` / `.html` / `.rtf` /
//  `.rtfd`, singly or as a folder tree whose subfolders become notebook folders. This is
//  the import half of the export contract in `NoteStore.export(to:format:)` — a bundle
//  this app wrote re-imports with its folders, images and checkbox states intact.
//
//  Three decisions worth their comments:
//
//  * Markdown is imported by way of `NoteDocument.htmlBody(markdown:)` → the HTML reader,
//    because that is the ONLY route to real `NSTextTableBlock`s and `NSTextList`s from
//    text, and it is the same renderer the export uses, so what goes out is exactly what
//    comes back. A file whose converted form carries no structure at all stays PLAIN
//    text: 1000 imported `.md` notes must not become 1000 rich sidecars for paragraphs
//    that were never formatted.
//  * An imported rich body becomes the store's OWN markdown + `attachments/<uuid>/` layout
//    (not the source file's bytes), because that is what `NoteStore` reads back.
//  * This SDK exposes no `documentURL` reading key, so a relative `<img src>` never
//    resolves. Every local reference is therefore inlined as a `data:` URI before the
//    HTML reaches the reader — otherwise an imported bundle loses its images silently. A
//    reference the resolver cannot answer is deleted with its `<img>` tag, because the
//    reader turns a dead reference into a 16×16 broken-image tile.
//  * One file = one note, and a note whose projection is empty is SKIPPED rather than
//    stored blank (`NoteStore` refuses blank bodies, and an alert per file would be
//    worse than a count in the report).
//

import AppKit
import Foundation

/// One parsed import candidate, already split into the forms the store writes.
nonisolated struct NoteDraft: Sendable {
    /// The `.txt` projection: the source text for a structure-free file, the rendered
    /// projection for a rich one.
    let plain: String
    /// The markdown body (the store's rich sidecar), nil when the note is plain. Image
    /// references are already re-pointed at `assets.name`s below.
    let markdown: String?
    /// Image bytes, keyed by the bare name the markdown now references (`img-1.png`).
    let assets: [NoteAsset]
    /// Notebook folder to file it under (from the directory tree), nil = root.
    let folderName: String?
    /// Date recovered from a `yyyy-MM-dd HHmm - …` file name; nil = the file's mtime.
    let date: Date?
    let modified: Date?
    let imageCount: Int
}

nonisolated enum NoteImport {
    /// Extensions considered, lower-cased. `.markdown` and `.htm` are aliases because
    /// exported bundles from other tools use them.
    static let supportedExtensions: Set<String> = [
        "md", "markdown", "txt", "html", "htm", "rtf", "rtfd",
    ]

    /// Directory names that are plumbing, not notes: an image sidecar folder, a mail
    /// attachment folder, AppleDouble junk, or an Obsidian/Notion metadata folder.
    static let skippedDirectories: Set<String> = [
        "assets", "attachments", "images", "files", "__macosx", ".obsidian", ".trash",
        ".notion", "resources",
    ]

    /// A single note body over 8 MB is almost certainly a video or a raw paste; reading
    /// it would block the import for seconds and produce a blob nobody can open.
    static let maxFileBytes = 8_000_000
    static let maxNotes = 500

    // MARK: - Discovery

    /// Every importable file under `urls`, `.rtfd` PACKAGES kept as one leaf (walking into
    /// one would import `TXT.rtf` as a separate note), hidden entries and image folders
    /// skipped, newest-last so a truncated import keeps the files a user named first.
    static func files(in urls: [URL], limit: Int = maxNotes) -> [URL] {
        let manager = FileManager.default
        var found: [URL] = []
        var seenDirectories = Set<String>()

        func isLeafPackage(_ url: URL) -> Bool {
            url.hasDirectoryPath && url.pathExtension.lowercased() == "rtfd"
        }

        func walk(_ url: URL, depth: Int) {
            guard found.count < limit else { return }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
            let name = url.lastPathComponent
            guard !name.hasPrefix("."), !skippedDirectories.contains(name.lowercased()) else { return }
            if isLeafPackage(url) {
                appendIfWanted(url, manager: manager, into: &found, limit: limit)
                return
            }
            if isDirectory.boolValue {
                guard depth < 6, seenDirectories.insert(url.path).inserted else { return }
                let children = (try? manager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [])) ?? []
                // Files before folders: a bundle exports its notes at its top level, and a
                // depth-first walk would drown the limit in whatever subfolder sorts first.
                for child in children where !child.hasDirectoryPath {
                    appendIfWanted(child, manager: manager, into: &found, limit: limit)
                }
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where child.hasDirectoryPath {
                    walk(child, depth: depth + 1)
                }
                return
            }
            appendIfWanted(url, manager: manager, into: &found, limit: limit)
        }

        for url in urls { walk(url, depth: 0) }
        return Array(found.prefix(limit))
    }

    private static func appendIfWanted(_ url: URL,
                                       manager: FileManager,
                                       into found: inout [URL],
                                       limit: Int) {
        guard supportedExtensions.contains(url.pathExtension.lowercased()),
              found.count < limit else { return }
        if url.pathExtension.lowercased() != "rtfd",
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > maxFileBytes { return }
        found.append(url)
    }

    /// The first directory component below the picked root, so `root/工作/会议/x.md`
    /// files into 「工作」 — notebook folders are single level by design.
    static func folderName(for url: URL, root: URL) -> String? {
        let rootPath = root.hasDirectoryPath ? root.path : root.deletingLastPathComponent().path
        guard url.path.hasPrefix(rootPath + "/") else { return nil }
        let relative = String(url.path.dropFirst(rootPath.count + 1))
        let parts = relative.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let name = parts[0]
        guard !skippedDirectories.contains(name.lowercased()), !name.hasPrefix(".") else { return nil }
        return String(name.prefix(40))
    }

    /// `2026-12-30 1430 - 项目计划.md` → that date. Returns nil for any other name so the
    /// caller falls back to the file's modification time.
    static func date(from url: URL) -> Date? {
        let stem = url.deletingPathExtension().lastPathComponent
        let head = String(stem.prefix(16))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        formatter.isLenient = false
        guard head.count == 16, let parsed = formatter.date(from: head) else { return nil }
        return parsed
    }

    // MARK: - Parsing

    /// Reads one file. Runs on the main actor (the HTML/RTF readers are AppKit), which is
    /// why the caller keeps the directory walk detached and this step sequential.
    static func draft(for url: URL, rootURL: URL) -> NoteDraft? {
        let ext = url.pathExtension.lowercased()
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        let fallbackFolder = folderName(for: url, root: rootURL)
        let parsedDate = date(from: url)

        if ext == "rtfd" {
            guard let attributed = rich(fromRTFD: url) else { return nil }
            return draft(attributed: attributed, folderName: fallbackFolder,
                         date: parsedDate, modified: modified, rawText: nil)
        }
        if ext == "rtf" {
            guard let data = try? Data(contentsOf: url),
                  let attributed = NoteRichText.attributed(rtf: data) else { return nil }
            return draft(attributed: attributed, folderName: fallbackFolder,
                         date: parsedDate, modified: modified, rawText: nil)
        }

        guard let source = readText(from: url) else { return nil }
        if ext == "txt" {
            let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return NoteDraft(plain: text, markdown: nil, assets: [], folderName: fallbackFolder,
                             date: parsedDate, modified: modified, imageCount: 0)
        }

        let html = ext == "html" || ext == "htm" ? source : NoteDocument.htmlBody(markdown: source)
        let directory = url.deletingLastPathComponent()
        let inlined = inlineLocalImages(in: html) { target in
            if let data = localImageData(for: target, relativeTo: directory) { return data }
            // Compatibility with bundles exported before folder asset paths were fixed:
            // those notes referenced root-level `assets/…` from inside a folder.
            if target.hasPrefix("assets/"), directory.lastPathComponent != "assets" {
                return localImageData(for: target, relativeTo: directory.deletingLastPathComponent())
            }
            return nil
        }
        guard let attributed = NoteRichText.attributed(html: inlined) else {
            // A page the reader cannot parse is still words on disk: keep the text rather
            // than drop the note.
            let text = stripTags(source).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return NoteDraft(plain: text, markdown: nil, assets: [], folderName: fallbackFolder,
                             date: parsedDate, modified: modified, imageCount: 0)
        }
        return draft(attributed: attributed, folderName: fallbackFolder,
                     date: parsedDate, modified: modified,
                     rawText: (ext == "txt" || ext == "md" || ext == "markdown")
                         ? source.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
    }

    /// Turns a converted document into a draft, deciding plain vs rich here so the rule is
    /// in ONE place: only a body whose structure the user could not retype by hand earns
    /// an RTFD blob.
    private static func draft(attributed raw: NSAttributedString,
                              folderName: String?,
                              date: Date?,
                              modified: Date?,
                              rawText: String?) -> NoteDraft? {
        let attributed = NSMutableAttributedString(attributedString: raw)
        NoteRichText.normalizeFonts(in: attributed, keepBold: true)
        let images = NoteRichText.countAttachments(attributed)
        if !NoteRichText.hasStructure(attributed) {
            let text = (rawText ?? attributed.string).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return NoteDraft(plain: text, markdown: nil, assets: [], folderName: folderName,
                             date: date, modified: modified, imageCount: images)
        }
        // Re-serializing through the loaded document (instead of keeping the source file's
        // bytes) is deliberate: it is the SAME writer the store uses for a note the user
        // edited, so an import cannot produce a body the editor would rewrite anyway.
        var index = 0
        var assets: [NoteAsset] = []
        let markdown = NoteDocument.markdown(of: attributed) { data, ext in
            index += 1
            let name = "img-\(index).\(ext)"
            assets.append(NoteAsset(name: name, data: data))
            return name
        }
        let plain = NoteRichText.plainProjection(of: attributed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else {
            // Structure but no words: an image-only import still needs a projection the
            // row can show, and the images must not be dropped with it.
            guard images > 0 else { return nil }
            return NoteDraft(plain: "图片", markdown: markdown, assets: assets,
                             folderName: folderName, date: date, modified: modified,
                             imageCount: images)
        }
        return NoteDraft(plain: plain,
                         markdown: markdown,
                         assets: assets,
                         folderName: folderName,
                         date: date,
                         modified: modified,
                         imageCount: images)
    }

    /// An `.rtfd` is either a package directory (TextEdit, our RTFD export) or a flat blob
    /// (our own storage shape). Both are handled because a user will hand us both.
    private static func rich(fromRTFD url: URL) -> NSAttributedString? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            // The readable member is `TXT.rtf` inside the bundle; anything else in there
            // is attachment payload the reader picks up through the same bytes.
            for name in ["TXT.rtf", "TXT.rtfd"] {
                let member = url.appendingPathComponent(name)
                if let data = try? Data(contentsOf: member),
                   let attributed = NoteRichText.attributed(rtfd: data) {
                    return attributed
                }
            }
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return NoteRichText.attributed(rtfd: data) ?? NoteRichText.attributed(rtf: data)
    }

    // MARK: - Text + image plumbing

    /// UTF-8 first, then the legacy encodings an exported `.txt` from another tool can
    /// carry. `String(contentsOf:encoding:)` throws on a mismatch, so each attempt is
    /// independent, and the last resort replaces invalid bytes instead of failing.
    static func readText(from url: URL) -> String? {
        if let plain = try? String(contentsOf: url, encoding: .utf8) { return plain }
        let legacy: [String.Encoding] = [.utf16, .isoLatin1, .shiftJIS,
                                         .japaneseEUC, .windowsCP1252]
        for encoding in legacy {
            if let text = try? String(contentsOf: url, encoding: encoding) { return text }
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Rewrites every `<img>` the resolver can answer into a `data:` URI and DELETES the rest.
    ///
    /// Dropping the unresolvable tags is not cosmetic — measured on this SDK, a reference the
    /// HTML reader cannot load still produces an attachment: a 1656-byte `Attachment.png`
    /// 16×16 broken-image tile, and a remote `src` costs ~1.2 s of network wait per image
    /// inside a parse that has no business touching the network. A note that lost one picture
    /// beats a note full of grey squares, and the import report still says how many images the
    /// body kept.
    ///
    /// Existing `data:` URIs pass through: they already carry their bytes.
    static func inlineLocalImages(in html: String, resolver: (String) -> Data?) -> String {
        guard html.lowercased().contains("<img") else { return html }
        guard let expression = try? NSRegularExpression(
            pattern: "<img\\b[^>]*?src\\s*=\\s*[\"']([^\"']*)[\"'][^>]*?>",
            options: [.caseInsensitive]) else { return html }
        let owner = html as NSString
        var matches: [NSTextCheckingResult] = []
        expression.enumerateMatches(in: html, range: NSRange(location: 0, length: owner.length)) {
            match, _, _ in
            if let match { matches.append(match) }
        }
        guard !matches.isEmpty else { return html }
        var out = html
        // Last match first so earlier ranges keep their offsets.
        for match in matches.reversed() {
            let target = owner.substring(with: match.range(at: 1))
            let lowered = target.lowercased()
            if lowered.hasPrefix("data:") { continue }
            guard let data = resolver(target),
                  let prepared = NoteRichText.preparedImage(from: data) else {
                out = (out as NSString).replacingCharacters(in: match.range, with: "")
                continue
            }
            let mime = prepared.1 == "jpg" ? "image/jpeg" : "image/\(prepared.1)"
            let uri = "data:\(mime);base64,\(prepared.0.base64EncodedString())"
            out = (out as NSString).replacingCharacters(in: match.range,
                                                        with: "<img src=\"\(uri)\" alt=\"图片\">")
        }
        return out
    }

    /// Resolves one HTML/Markdown image reference against a file's own directory. Anything
    /// remote or unresolvable returns nil, which leaves the reference as it was.
    static func localImageData(for target: String, relativeTo directory: URL) -> Data? {
        let lowered = target.lowercased()
        if lowered.hasPrefix("data:") || lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            return nil
        }
        let decoded = target.removingPercentEncoding ?? target
        let candidate: URL
        if decoded.hasPrefix("file://"), let url = URL(string: decoded) {
            candidate = url
        } else if decoded.hasPrefix("/") {
            candidate = URL(fileURLWithPath: decoded)
        } else {
            candidate = directory.appendingPathComponent(decoded)
        }
        guard let data = try? Data(contentsOf: candidate), !data.isEmpty,
              NoteRichText.imageExtension(data) != nil else { return nil }
        return data
    }

    /// Crude tag stripper for a page the HTML reader rejected — enough to keep the words.
    static func stripTags(_ html: String) -> String {
        var out = html
        for pattern in ["<script[^>]*>[\\s\\S]*?</script>", "<style[^>]*>[\\s\\S]*?</style>"] {
            out = replaceAll(out, pattern, with: "")
        }
        out = replaceAll(out, "<br\\s*/?>", with: "\n")
        out = replaceAll(out, "</p>", with: "\n")
        out = replaceAll(out, "<[^>]+>", with: " ")
        out = out.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return out
    }

    private static func replaceAll(_ text: String, _ pattern: String, with replacement: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        return expression.stringByReplacingMatches(in: text,
                                                 range: NSRange(location: 0, length: (text as NSString).length),
                                                 withTemplate: replacement)
    }
}

// MARK: - Path hygiene

extension String {
    /// A filesystem-safe single path component: no slashes, no leading dot, no control
    /// characters, no trailing whitespace or period (Finder refuses those), and short
    /// enough to leave room for a date prefix and an extension.
    nonisolated var sanitizedPathComponent: String {
        var out = ""
        out.reserveCapacity(count)
        for character in self {
            if character == "/" || character == ":" || character.isNewline {
                out.append(" ")
            } else if character.unicodeScalars.first.map({ $0.value < 32 }) == true {
                continue
            } else {
                out.append(character)
            }
        }
        out = out.trimmingCharacters(in: .whitespaces)
        while out.hasPrefix(".") { out.removeFirst() }
        while out.hasSuffix(".") || out.hasSuffix(" ") { out.removeLast() }
        return String(out.prefix(80))
    }
}
