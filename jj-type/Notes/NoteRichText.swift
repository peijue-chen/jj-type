//
//  NoteRichText.swift
//  jj-type
//
//  The rich-text layer of 笔记: how a body is loaded into the editor, how it projects to
//  plain text, and how the format toolbar's structures are built.
//
//  What this file encodes about the SDK (every claim below was measured here, because the
//  assumptions read straight out of the docs are wrong):
//   * `NSAttributedString.data(from:)` with `.rtfd` DROPS attachments — a body holding one
//     500 KB PNG writes 452 bytes and reads back with `attachments=0`; `fileWrapper(from:)`
//     produces a package with `TXT.rtf` and NO image member. `NSTextView` exposes no
//     `writeRTFD`/`rtfFromRange` selector either. So RTFD is an IMPORT format only, never
//     ours, and the HTML round trip (markdown → `NoteDocument.htmlBody` → this reader) is
//     the storage path.
//   * the HTML reader DOES decode a `data:` URI into a real attachment (payload and
//     width/height both come back) and DOES build editable `NSTextTableBlock`s and
//     `NSTextList`s from `<table>`/`<ul>`, which is why tables exist here at all;
//   * the HTML reader without `.characterEncoding` decodes UTF-8 bytes as the machine's
//     legacy ANSI codepage (cp936 here) — Chinese bodies arrive as 椤圭洰璁″垝 unless the
//     encoding is stated;
//   * an attachment's payload views are mutually exclusive: assigning `contents` clears
//     `fileWrapper` and `image`, and a `fileWrapper`-only attachment reports
//     `image.size == 0`, which collapses its line. Setting `image` alone draws correctly
//     AND returns the original bytes.
//
//  A note therefore costs up to THREE sidecars (see NoteStore): `<uuid>.txt` (the plain
//  projection, which keeps search, previews, tags, counts and the TXT export working
//  without parsing anything), `<uuid>.md` (the markdown body) and `attachments/<uuid>/`
//  (image bytes the markdown references) — the last two only when `hasRichBody` is set.
//

import AppKit
import CoreGraphics
import ImageIO

/// The editor's type scale, shared by the toolbar, the writers and the importers.
nonisolated enum NoteTypography {
    static let bodySize: CGFloat = 14
    /// Level 1 → 24 pt, 2 → 19, 3 → 16.
    static let headingSize: [CGFloat] = [24, 19, 16]
    static let listIndent: CGFloat = 20
    /// To-dos are TEXT markers: `☐` / `☑` survive every writer, map 1:1 onto Markdown's
    /// `- [ ]` / `- [x]`, stay searchable, and cost no private list subclass.
    static let todoOpen = "☐ "
    static let todoDone = "☑ "
    static let todoBareCharacters: Set<Character> = ["☐", "☑", "▢", "□", "◻", "◽", "✅", "▪", "☑︎", "□︎"]
    /// The object-replacement character an `NSTextAttachment` occupies.
    static let attachmentCharacter = "\u{FFFC}"

    static func bodyFont() -> NSFont { NSFont.systemFont(ofSize: bodySize) }

    static func font(size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        var descriptor = NSFont.systemFont(ofSize: size).fontDescriptor
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        if !traits.isEmpty { descriptor = descriptor.withSymbolicTraits(traits) }
        return NSFont(descriptor: descriptor, size: size) ?? NSFont.systemFont(ofSize: size)
    }

    static func headingFont(level: Int) -> NSFont {
        let index = Swift.min(Swift.max(level, 1), headingSize.count) - 1
        return font(size: headingSize[index], bold: true, italic: false)
    }

    /// Level 1–3 from a font, or nil for body text. Size alone decides: a bold 14 pt run
    /// is emphasis, not a heading, and storing the level anywhere else would not
    /// survive the RTFD writer.
    static func headingLevel(for font: NSFont?) -> Int? {
        guard let size = font?.pointSize else { return nil }
        if size >= 22 { return 1 }
        if size >= 18 { return 2 }
        if size >= 15 { return 3 }
        return nil
    }
}

/// Rich-body codec and structure builders. `nonisolated` because `NoteDocument`'s
/// export walk (also nonisolated) reads attachments through it; nothing here holds
/// state, and the AppKit objects it touches are per-call, not shared.
nonisolated final class NoteRichText {
    // MARK: Blob codec

    static func attributed(rtfd data: Data) -> NSAttributedString? {
        try? NSAttributedString(data: data,
                                options: [.documentType: NSAttributedString.DocumentType.rtfd],
                                documentAttributes: nil)
    }

    static func attributed(rtf data: Data) -> NSAttributedString? {
        try? NSAttributedString(data: data,
                                options: [.documentType: NSAttributedString.DocumentType.rtf],
                                documentAttributes: nil)
    }

    /// HTML is the ONLY body format this module can round trip (see the storage note in
    /// NoteStore): the RTFD writer DROPS attachments outright on this SDK (`data(from:)`
    /// with `.rtfd` on a body holding a 500 KB PNG yields 452 bytes and reads back with
    /// `attachments=0`), and `NSTextView` exposes no RTFD writer either. Tables come from
    /// the same path because it is the only route to real `NSTextTableBlock`s.
    ///
    /// `.characterEncoding` is not optional: without it the reader decodes the UTF-8 bytes
    /// with the machine's legacy codepage (`.ansi` = cp936 here), which turned 项目计划 into
    /// 椤圭洰璁″垝 — every Chinese body arrives as garbage.
    static func attributed(html: String) -> NSAttributedString? {
        guard let loaded = try? NSAttributedString(
            data: Data(html.utf8),
            options: [.documentType: NSAttributedString.DocumentType.html,
                      .characterEncoding: String.Encoding.utf8.rawValue],
            documentAttributes: nil) else { return nil }
        let storage = NSMutableAttributedString(attributedString: loaded)
        normalizeImportedLists(in: storage)
        normalizeImportedAttachments(in: storage)
        return storage
    }

    // MARK: Imported image normalization

    /// The width an attachment is fitted to before the pane knows its own. The controller
    /// re-runs `fitAttachments(in:maxWidth:)` on load and on resize, so this only has to be
    /// big enough that a zero-sized run never collapses.
    static let nominalAttachmentWidth: CGFloat = 560

    /// Turns the HTML reader's image runs into the same shape the paste path builds.
    ///
    /// Measured: a `data:` URI comes back with its bytes in `fileWrapper` but `image == nil`
    /// and `bounds == .zero` — a run with no drawing surface — while a reference that could not
    /// load comes back as the reader's 16×16 `Attachment.png` broken-image tile. This pass
    /// rebuilds the first through `attachment(data:…)` (which keeps the original bytes, so an
    /// imported JPEG is not re-encoded to PNG by the next save) and deletes the second along
    /// with its object-replacement character.
    ///
    /// Runs are walked back to front: each deletion shifts every offset behind it.
    static func normalizeImportedAttachments(in storage: NSMutableAttributedString) {
        guard storage.length > 0 else { return }
        var runs: [NSRange] = []
        storage.enumerateAttribute(.attachment,
                                   in: NSRange(location: 0, length: storage.length)) { value, run, _ in
            if value is NSTextAttachment { runs.append(run) }
        }
        for run in runs.reversed() {
            guard let original = storage.attribute(.attachment, at: run.location,
                                                   effectiveRange: nil) as? NSTextAttachment,
                  let data = attachmentPayload(original),
                  !isPlaceholder(original, payload: data),
                  let rebuilt = attachment(data: data,
                                           fileExtension: imageExtension(data) ?? "png",
                                           displayWidth: nominalAttachmentWidth) else {
                storage.removeAttribute(.attachment, range: run)
                storage.deleteCharacters(in: run)
                continue
            }
            storage.addAttribute(.attachment, value: rebuilt, range: run)
        }
    }

    /// The reader's stand-in for a picture it could not fetch. Its own filename is the exact
    /// signal; the size floor catches a placeholder on an OS that renames it, and a genuine
    /// 16 pt icon is not worth a note body's attachment folder either.
    private static func isPlaceholder(_ attachment: NSTextAttachment, payload: Data) -> Bool {
        if attachment.fileWrapper?.preferredFilename == "Attachment.png" { return true }
        guard let image = NSImage(data: payload) else { return true }
        return image.size.width < 24 || image.size.height < 24
    }

    // MARK: Imported list normalization

    /// The HTML reader emits BOTH forms of a list item at once: a real `NSTextList` on the
    /// paragraph style (`{disc}` / `{decimal}`, `startingItemNumber` 1, depth via
    /// `headIndent` = 36 pt per level) AND the marker as literal text — `"\t•\t甲"`,
    /// `"\t2\t乙"`, nested as `"\t◦\t"`. Measured, so the doubling is not speculation: the
    /// layout would draw a bullet and then the same bullet again from the text.
    ///
    /// This pass deletes the literal marker text and re-scales the indent onto
    /// `NoteTypography.listIndent`, so an imported list looks exactly like one the 列表
    /// button made, and the plain projection / `isPlain` / the markdown writer all see the
    /// single `textLists` representation instead of having to decode tab glyphs.
    static func normalizeImportedLists(in storage: NSMutableAttributedString) {
        let text = storage.string as NSString
        // Back to front: each hit shortens the string, so forward offsets would land on the
        // wrong characters from the second paragraph onward (the first marker was eaten, the
        // rest stayed — measured before this ordering).
        var cursor = text.length
        while cursor > 0 {
            // Newline-delimited paragraphs, ONE at a time: `lineRange(for:)` given a
            // multi-line range returns the whole span, which silently swallowed every later
            // list item into the paragraph being processed. Scanning back from the cursor
            // also guarantees the loop always moves (an empty paragraph used to spin).
            var start = cursor - 1
            while start > 0, text.character(at: start - 1) != 10 { start -= 1 }
            let paragraph = NSRange(location: start, length: cursor - start)
            cursor = start
            let line = text.substring(with: paragraph)
            guard let match = importedMarkerExpression.firstMatch(in: line, range: NSRange(location: 0, length: line.count)),
                  match.numberOfRanges == 2 else { continue }
            let marker = (line as NSString).substring(with: match.range(at: 1))
            let style = storage.paragraphStyleCopy(at: paragraph.location)
            let depth = Swift.max(1, Int((style.headIndent / 36).rounded()))
            let numbered = !marker.isEmpty && marker.allSatisfy { $0.isNumber }
            // Prefer the reader's own list object: it already carries the marker format and
            // the `startingItemNumber` the item showed. Only invent one when it is missing.
            let existing = style.textLists.first
            let list: NSTextList
            if let existing, (existing.markerFormat == .decimal) == numbered {
                list = existing
            } else if numbered {
                list = NSTextList(markerFormat: .decimal, options: [],
                                  startingItemNumber: Int(marker) ?? 1)
            } else {
                list = NSTextList(markerFormat: marker == "◦" ? .circle : .disc, options: 0)
            }
            storage.deleteCharacters(in: NSRange(location: paragraph.location,
                                                length: NSMaxRange(match.range)))
            let written = NSRange(location: paragraph.location,
                                  length: paragraph.length - match.range.length)
            guard written.length >= 0 else { continue }
            let rebuilt = storage.paragraphStyleCopy(at: paragraph.location)
            rebuilt.textLists = [list]
            rebuilt.headIndent = CGFloat(depth) * NoteTypography.listIndent
            rebuilt.firstLineHeadIndent = CGFloat(depth - 1) * NoteTypography.listIndent
            storage.addAttribute(.paragraphStyle, value: rebuilt, range: written)
        }
    }

    /// `^\t<marker>\t` — the reader's list-item prefix. `• ◦ ▪ ● ○ ■ □` for unordered levels
    /// and digits for ordered ones; the digit class also catches a `10` two-character number.
    private static let importedMarkerExpression = try! NSRegularExpression(
        pattern: "^\\t([\u{2022}\u{25E6}\u{25AA}\u{25CF}\u{25CB}\u{25A0}\u{25A1}0-9]+)\\t")

    /// The shared body loader: markdown → the export renderer's HTML → an editable
    /// document. `resolveImage` turns a reference (`assets/img-1.png`) into bytes, which
    /// `inlineLocalImages` then embeds as `data:` URIs because this SDK has no
    /// `documentURL` reading key, so a relative `src` would simply vanish.
    static func attributed(markdown: String,
                           resolveImage: (String) -> Data?) -> NSAttributedString? {
        let fragment = NoteDocument.htmlBody(markdown: markdown)
        let inlined = NoteImport.inlineLocalImages(in: fragment, resolver: resolveImage)
        return attributed(html: inlined)
    }

    // MARK: Plain projection

    /// The body as the index and the search index see it. Table cells are already one
    /// paragraph each, so a table reads as one cell per line; a paragraph holding
    /// nothing but an image contributes 「图片」 once, so an image-only note is neither
    /// empty (which the store refuses) nor unsearchable.
    static func plainProjection(of attributed: NSAttributedString) -> String {
        // HTML tables use NBSP as an empty-cell placeholder. It is not user content and
        // must not inflate search text or character counts.
        let raw = attributed.string.replacingOccurrences(of: "\u{00A0}", with: " ")
        let projected: String
        if raw.contains(NoteTypography.attachmentCharacter) {
            let lines = raw.components(separatedBy: "\n")
            var sawImage = false
            // One marker for the whole body, not one per image: 「图片」 repeated five times would
            // flood the preview of a note that is a screenshot. It stays INLINE where the picture
            // sits — appended at the end it named a screenshot between two paragraphs after both,
            // which read as a phantom line in every search result.
            let mapped = lines.map { line -> String in
                guard line.contains(NoteTypography.attachmentCharacter) else { return line }
                let replacement = sawImage ? "" : "图片"
                sawImage = true
                return line.replacingOccurrences(of: NoteTypography.attachmentCharacter, with: replacement)
                    .trimmingCharacters(in: .whitespaces)
            }
            projected = trimmingTrailing(mapped.joined(separator: "\n"))
        } else {
            projected = trimmingTrailing(raw)
        }
        // A table with no text yet is still a real note. Refusing it as "blank" meant
        // inserting a table into a new note silently failed to save the first draft.
        if projected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           containsTable(attributed) {
            return "表格"
        }
        return projected
    }

    private static func trimmingTrailing(_ text: String) -> String {
        var out = Substring(text)
        while out.last == "\n" || out.last == "\u{FFFC}" || out.last == "\u{2029}" { out = out.dropLast() }
        return String(out)
    }

    /// Whether a body is exactly what a plain-text editor would hold: no font beyond the
    /// body size, no colour, no list/table/indent geometry, no attachment. When it is,
    /// the store drops the `.rtfd` sidecar instead of paying for a blob that adds
    /// nothing — the overwhelmingly common note stays a `.txt`.
    static func isPlain(_ attributed: NSAttributedString) -> Bool {
        guard attributed.length > 0 else { return true }
        let base = NoteTypography.bodyFont()
        var plain = true
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) {
            attributes, _, stop in
            let background = attributes[.backgroundColor] as? NSColor
            if attributes[.attachment] != nil
                || attributes[.link] != nil
                || attributes[.baselineOffset] != nil
                || (attributes[.strikethroughStyle] as? Int ?? 0) != 0
                || (attributes[.underlineStyle] as? Int ?? 0) != 0
                || (background != nil && !(background?.isEffectivelyClear ?? true))
                || ((attributes[.foregroundColor] as? NSColor).map { !$0.isEffectivelyTextColor } ?? false) {
                plain = false
                stop.pointee = true
                return
            }
            if let font = attributes[.font] as? NSFont {
                let traits = font.fontDescriptor.symbolicTraits
                if abs(font.pointSize - base.pointSize) > 0.4
                    || traits.contains(.bold) || traits.contains(.italic) {
                    plain = false
                    stop.pointee = true
                    return
                }
            }
            if let style = attributes[.paragraphStyle] as? NSParagraphStyle,
               !style.textLists.isEmpty || !style.textBlocks.isEmpty
                || style.headIndent > 0.5 || style.firstLineHeadIndent > 0.5
                || style.paragraphSpacing > 0.5 || style.lineSpacing > 0.5
                || style.maximumLineHeight > base.pointSize * 1.5
                || style.alignment != .natural {
                plain = false
                stop.pointee = true
                return
            }
        }
        return plain
    }

    /// Whether a document carries anything the user could not reproduce by typing: an
    /// image, a table, a list, a link, a heading, emphasis or a colour. Import uses this
    /// instead of `isPlain` because a converted web page always arrives with paragraph
    /// spacing, and treating that as "rich" would buy every imported `.txt` a blob.
    static func hasStructure(_ attributed: NSAttributedString) -> Bool {
        guard attributed.length > 0 else { return false }
        let base = NoteTypography.bodyFont()
        var rich = false
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) {
            attributes, _, stop in
            let font = attributes[.font] as? NSFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let background = attributes[.backgroundColor] as? NSColor
            let color = attributes[.foregroundColor] as? NSColor
            let style = attributes[.paragraphStyle] as? NSParagraphStyle
            if attributes[.attachment] != nil
                || attributes[.link] != nil
                || (attributes[.underlineStyle] as? Int ?? 0) != 0
                || (attributes[.strikethroughStyle] as? Int ?? 0) != 0
                || traits.contains(.bold) || traits.contains(.italic)
                || (font.map { NoteTypography.headingLevel(for: $0) != nil } ?? false)
                || (color != nil && color?.isEffectivelyTextColor == false)
                || (background != nil && background?.isEffectivelyClear == false)
                || (style.map { !$0.textLists.isEmpty || !$0.textBlocks.isEmpty } ?? false) {
                rich = true
                stop.pointee = true
                return
            }
            _ = base
        }
        return rich
    }

    static func countAttachments(_ attributed: NSAttributedString) -> Int {
        guard attributed.length > 0 else { return 0 }
        var count = 0
        attributed.enumerateAttribute(.attachment,
                                      in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if value is NSTextAttachment { count += 1 }
        }
        return count
    }

    /// A plain note opened into the rich editor: same text, uniform body type, and no
    /// attributes inherited from whatever the writer last left behind.
    static func plainBody(_ text: String) -> NSMutableAttributedString {
        NSMutableAttributedString(string: text, attributes: [
            .font: NoteTypography.bodyFont(),
            .foregroundColor: NSColor.textColor,
        ])
    }

    // MARK: Images

    /// Bytes to store, plus their extension. Anything past `maxEdge` on a side or
    /// heavier than `maxBytes` is resampled and re-encoded: a 12 MB phone photo pasted
    /// into a note would otherwise live in Application Support forever and slow down
    /// every load of that body.
    static func preparedImage(from data: Data,
                             maxEdge: CGFloat = 1800,
                             maxBytes: Int = 1_200_000) -> (Data, String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return NSImage(data: data) != nil ? (data, imageExtension(data) ?? "png") : nil
        }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        guard width > 0, height > 0 else { return nil }
        let hasAlpha = cg.alphaInfo != .none
            && cg.alphaInfo != .noneSkipLast && cg.alphaInfo != .noneSkipFirst
        let extensionHint = imageExtension(data) ?? (hasAlpha ? "png" : "jpg")
        let scale = Swift.min(1, maxEdge / Swift.max(width, height))
        guard scale < 1 || data.count > maxBytes else { return (data, extensionHint) }

        let target = NSSize(width: Swift.max(1, (width * scale).rounded()),
                            height: Swift.max(1, (height * scale).rounded()))
        guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil,
                                           pixelsWide: Int(target.width),
                                           pixelsHigh: Int(target.height),
                                           bitsPerSample: 8,
                                           samplesPerPixel: hasAlpha ? 4 : 3,
                                           hasAlpha: hasAlpha,
                                           isPlanar: false,
                                           colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0,
                                           bitsPerPixel: 0) else {
            return (data, extensionHint)
        }
        guard let context = NSGraphicsContext(bitmapImageRep: canvas) else { return (data, extensionHint) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        if !hasAlpha {
            NSColor.white.setFill()
            NSRect(origin: .zero, size: target).fill()
        }
        NSImage(cgImage: cg, size: target).draw(in: NSRect(origin: .zero, size: target),
                                               from: .zero,
                                               operation: .copy,
                                               fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        if hasAlpha, let png = canvas.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        for quality in [0.82, 0.7, 0.55] {
            if let jpeg = canvas.representation(using: .jpeg,
                                               properties: [.compressionFactor: quality]) {
                return (jpeg, "jpg")
            }
        }
        return (data, extensionHint)
    }

    static func imageExtension(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let uti = CGImageSourceGetType(source) as String? else { return nil }
        if uti.contains("jpeg") || uti.contains("jpg") { return "jpg" }
        if uti.contains("png") { return "png" }
        if uti.contains("gif") { return "gif" }
        if uti.contains("tiff") { return "tiff" }
        if uti.contains("webp") { return "webp" }
        // HEIC/HEIF have no portable decoder in every viewer, and the export writes
        // files people open elsewhere, so they are re-encoded to PNG.
        if uti.contains("heic") || uti.contains("heif") { return "png" }
        return nil
    }

    /// Builds an image attachment. ONLY `image` is set on the underlying object, and the
    /// reason is measured rather than guessed: assigning `contents` CLEARS the wrapper and the
    /// derived image (`img=(0,0)`), and a `fileWrapper`-only attachment reads back
    /// `image.size == 0`, so the line it sits on collapses. Setting `image` alone gives the
    /// layout a drawing surface, and the returned `NoteImageAttachment` keeps the original
    /// bytes for `attachmentPayload` / the Markdown writer.
    static func attachment(data: Data,
                           fileExtension: String,
                           displayWidth: CGFloat) -> NSTextAttachment? {
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let attachment = NoteImageAttachment(payload: data, fileExtension: fileExtension)
        attachment.image = image
        attachment.bounds = fittedBounds(natural: image.size, maxWidth: displayWidth)
        return attachment
    }

    /// A pasted/dropped image as body text: the attachment on its own line, so a
    /// screenshot reads as a block rather than an inline bump between two characters.
    static func imageBody(data: Data, fileExtension: String, displayWidth: CGFloat) -> NSAttributedString? {
        guard let attachment = attachment(data: data, fileExtension: fileExtension,
                                         displayWidth: displayWidth) else { return nil }
        let body = NSMutableAttributedString()
        body.append(NSAttributedString(string: "\n"))
        body.append(NSAttributedString(attachment: attachment))
        body.append(NSAttributedString(string: "\n"))
        body.addAttribute(.font, value: NoteTypography.bodyFont(),
                          range: NSRange(location: 0, length: body.length))
        return body
    }

    private static func fittedBounds(natural: NSSize, maxWidth: CGFloat) -> NSRect {
        let cap = Swift.max(maxWidth - 32, 120)
        let width = Swift.min(cap, natural.width)
        let height = Swift.max(16, (width / natural.width) * natural.height)
        // The negative Y origin sits the image on the text baseline instead of floating
        // a line-height above it.
        return NSRect(x: 0, y: -Swift.min(8, height * 0.12), width: width, height: height)
    }

    /// Re-derives every image's display rectangle from its natural size, clamped to
    /// `maxWidth`. Required after each load (RTFD stores no bounds) and after a resize,
    /// or a wide screenshot forces the text view sideways.
    static func fitAttachments(in storage: NSMutableAttributedString, maxWidth: CGFloat) {
        guard maxWidth > 60, storage.length > 0 else { return }
        storage.enumerateAttribute(.attachment,
                                   in: NSRange(location: 0, length: storage.length)) { value, run, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            let size = attachmentImageSize(attachment)
            guard size.width > 0, size.height > 0 else { return }
            let wanted = fittedBounds(natural: size, maxWidth: maxWidth)
            guard abs(attachment.bounds.width - wanted.width) > 0.5
                || abs(attachment.bounds.height - wanted.height) > 0.5 else { return }
            attachment.bounds = wanted
            // Re-setting the attribute is what tells the layout manager the run moved.
            storage.addAttribute(.attachment, value: attachment, range: run)
        }
    }

    private static func attachmentImageSize(_ attachment: NSTextAttachment) -> NSSize {
        if let image = attachment.image, image.size.width > 0 { return image.size }
        if let data = attachmentPayload(attachment), let image = NSImage(data: data) { return image.size }
        return .zero
    }

    /// The image bytes behind an attachment. Order matters: a wrapper built by the HTML
    /// reader carries the decoded `data:` URI in `fileWrapper`, an attachment the user
    /// pasted may hold `contents`, and one we made ourselves has only `image` — whose
    /// bitmap must be re-encoded because there is no way back to the source file.
    static func attachmentPayload(_ attachment: NSTextAttachment) -> Data? {
        if let data = attachment.fileWrapper?.regularFileContents, !data.isEmpty { return data }
        if let data = attachment.contents, !data.isEmpty { return data }
        return imageData(from: attachment.image)
    }

    /// Bitmap → PNG bytes, used only when no original payload survives. A TIFF here would
    /// triple a note's size, so the rep is asked for PNG explicitly.
    static func imageData(from image: NSImage?) -> Data? {
        guard let image, image.size.width > 0, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: Structure

    /// A heading is the font size plus line metrics — the only form the RTFD writer
    /// keeps, and `NoteTypography.headingLevel(for:)` reads it back.
    static func applyHeading(to storage: NSMutableAttributedString, range: NSRange, level: Int?) {
        let style = storage.paragraphStyleCopy(at: range.location)
        var font = NoteTypography.bodyFont()
        if let level {
            font = NoteTypography.headingFont(level: level)
            style.minimumLineHeight = font.pointSize * 1.35
            style.maximumLineHeight = font.pointSize * 1.35
            style.paragraphSpacing = level == 1 ? 6 : 3
        } else {
            style.minimumLineHeight = 0
            style.maximumLineHeight = 0
            style.paragraphSpacing = 0
        }
        storage.addAttribute(.font, value: font, range: range)
        storage.addAttribute(.paragraphStyle, value: style, range: range)
    }

    enum ListKind: Int, CaseIterable {
        case none, bullet, numbered
    }

    /// `NSTextList` markers round-trip (`.disc` comes back as `{disc}`), so bullets and
    /// numbering are real lists rather than typed dashes — which is what makes Tab and
    /// auto-continuation work while the user writes.
    static func applyList(to storage: NSMutableAttributedString, paragraphRange: NSRange, kind: ListKind) {
        let style = storage.paragraphStyleCopy(at: paragraphRange.location)
        switch kind {
        case .none:
            style.textLists = []
            style.headIndent = 0
            style.firstLineHeadIndent = 0
        case .bullet:
            style.textLists = [NSTextList(markerFormat: .disc, options: 0)]
            style.headIndent = NoteTypography.listIndent
            style.firstLineHeadIndent = 0
        case .numbered:
            style.textLists = [NSTextList(markerFormat: .decimal, options: [], startingItemNumber: 1)]
            style.headIndent = NoteTypography.listIndent
            style.firstLineHeadIndent = 0
        }
        storage.addAttribute(.paragraphStyle, value: style, range: paragraphRange)
    }

    static func currentListKind(of style: NSParagraphStyle?) -> ListKind {
        guard let list = style?.textLists.first else { return .none }
        return list.markerFormat == .decimal ? .numbered : .bullet
    }

    /// To-do toggling rewrites the head of the line and keeps its font, indent and the
    /// trailing newline (dropping it would merge the paragraph into the next one).
    static func toggleTodo(in storage: NSMutableAttributedString, paragraphRange: NSRange) {
        let line = (storage.string as NSString).substring(with: paragraphRange)
        let hasNewline = line.hasSuffix("\n")
        let content = hasNewline ? String(line.dropLast()) : line
        let indent = String(content.prefix(while: { $0 == " " || $0 == "\t" }))
        var rest = String(content.dropFirst(indent.count))
        enum State { case plain, open, done }
        let state: State
        if rest.hasPrefix(NoteTypography.todoDone) {
            rest = String(rest.dropFirst(NoteTypography.todoDone.count))
            state = .done
        } else if rest.hasPrefix(NoteTypography.todoOpen) {
            rest = String(rest.dropFirst(NoteTypography.todoOpen.count))
            state = .open
        } else if let first = rest.first, NoteTypography.todoBareCharacters.contains(first) {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            state = .done
        } else {
            state = .plain
        }
        // Toggle in both directions: plain → open ☐, open → done ☑, done → open ☐.
        // The old code only ever wrote ☐ (so an open item never checked) or nothing
        // (so a checked item lost its marker entirely).
        let marker = state == .open ? NoteTypography.todoDone : NoteTypography.todoOpen
        var out = indent + marker + rest
        if hasNewline { out += "\n" }
        let font = storage.attribute(.font, at: paragraphRange.location, effectiveRange: nil) as? NSFont
            ?? NoteTypography.bodyFont()
        storage.replaceCharacters(in: paragraphRange, with: out)
        let written = NSRange(location: paragraphRange.location, length: (out as NSString).length)
        storage.addAttribute(.font, value: font, range: written)
        // A checklist item must not also draw a bullet. Its marker is literal text,
        // so clear the list geometry while retaining the rest of the paragraph style.
        let style = storage.paragraphStyleCopy(at: written.location)
        style.textLists = []
        style.headIndent = 0
        style.firstLineHeadIndent = 0
        storage.addAttribute(.paragraphStyle, value: style, range: written)
        applyTodoStrikethrough(to: storage, paragraphRange: written)
    }

    static func isTodoLine(_ line: String) -> Bool {
        let head = line.drop(while: { $0 == " " || $0 == "\t" })
        return head.hasPrefix(NoteTypography.todoOpen) || head.hasPrefix(NoteTypography.todoDone)
    }

    /// A finished to-do reads as struck-through grey, like Apple Notes.
    static func applyTodoStrikethrough(to storage: NSMutableAttributedString, paragraphRange: NSRange) {
        let line = (storage.string as NSString).substring(with: paragraphRange)
        let done = line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix(NoteTypography.todoDone)
        if done {
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                                 range: paragraphRange)
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                                 range: paragraphRange)
        } else {
            storage.removeAttribute(.strikethroughStyle, range: paragraphRange)
            storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: paragraphRange)
        }
    }

    /// A table comes from HTML because this SDK exposes no public insert path for
    /// `NSTextTableBlock`; the reader hands back real editable blocks whose cells are
    /// ordinary paragraphs, which is also what keeps their text searchable.
    static func table(rows: Int, columns: Int) -> NSAttributedString? {
        let rowCount = Swift.max(1, Swift.min(rows, 40))
        let columnCount = Swift.max(1, Swift.min(columns, 12))
        let percent = String(format: "%.4f", 100.0 / Double(columnCount))
        var html = "<html><head><style>"
            + "table{border-collapse:collapse;width:100%;table-layout:fixed;font-family:-apple-system;font-size:13px}"
            + "td{border:1px solid #9A9AA6;padding:5px 7px;vertical-align:top}"
            + "</style></head><body><table>"
        for _ in 0..<rowCount {
            html += "<tr>"
                + String(repeating: "<td width=\"\(percent)%\">&nbsp;</td>", count: columnCount)
                + "</tr>"
        }
        html += "</table></body></html>"
        guard let imported = attributed(html: html) else { return nil }
        let body = NSMutableAttributedString()
        let newline = NSAttributedString(string: "\n", attributes: [
            .font: NoteTypography.bodyFont(),
            .foregroundColor: NSColor.textColor,
        ])
        body.append(newline)
        body.append(imported)
        // HTML import leaves the body font as -apple-system 12, which reads small next
        // to a 14 pt note, so the table text is re-typed to the body scale.
        normalizeFonts(in: body, keepBold: true)
        body.append(newline)
        return body
    }

    /// Fonts inside an imported fragment (HTML/RTF) snapped to the body size so a paste
    /// from a web page does not arrive at 12 pt Times.
    static func normalizeFonts(in storage: NSMutableAttributedString, keepBold: Bool) {
        guard storage.length > 0 else { return }
        let base = NoteTypography.bodyFont()
        storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            if let font = value as? NSFont,
               NoteTypography.headingLevel(for: font) != nil,
               abs(font.pointSize - base.pointSize) > 0.4 {
                return
            }
            let traits = (value as? NSFont)?.fontDescriptor.symbolicTraits ?? []
            storage.addAttribute(.font,
                                 value: NoteTypography.font(size: base.pointSize,
                                                            bold: keepBold && traits.contains(.bold),
                                                            italic: traits.contains(.italic)),
                                 range: range)
        }
    }

    /// Merged ranges whose paragraph style carries a table block — the 删除表格 command
    /// needs them because a table has no single anchor character to select.
    static func tableRanges(in attributed: NSAttributedString) -> [NSRange] {
        guard attributed.length > 0 else { return [] }
        var ranges: [NSRange] = []
        attributed.enumerateAttribute(.paragraphStyle,
                                     in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle else { return }
            if style.textBlocks.contains(where: { $0 is NSTextTableBlock }) { ranges.append(range) }
        }
        var merged: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location <= NSMaxRange(last) + 1 {
                let end = Swift.max(NSMaxRange(last), NSMaxRange(range))
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Every paragraph whose style carries a table block, in document order. The HTML
    /// reader makes exactly one paragraph per cell, so this list IS the cell grid —
    /// which is how ⏎/⌫ inside a table move cell to cell without touching geometry.
    static func tableCells(in attributed: NSAttributedString) -> [NSRange] {
        guard attributed.length > 0 else { return [] }
        var cells: [NSRange] = []
        attributed.enumerateAttribute(.paragraphStyle,
                                     in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle else { return }
            if style.textBlocks.contains(where: { $0 is NSTextTableBlock }) { cells.append(range) }
        }
        return cells
    }

    static func containsTable(_ attributed: NSAttributedString) -> Bool {
        guard attributed.length > 0 else { return false }
        var found = false
        attributed.enumerateAttribute(.paragraphStyle,
                                    in: NSRange(location: 0, length: attributed.length)) { value, _, stop in
            if let style = value as? NSParagraphStyle,
               style.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// Clears font, colour, emphasis, links and paragraph structure while preserving
    /// the table block owned by EACH paragraph. Applying the first paragraph's style to
    /// the whole selection used to copy one cell's block onto other cells (or outside
    /// text), which corrupted the table. Removing foregroundColor outright also made
    /// cleared text black in dark mode; plain text must be explicitly `.textColor`.
    static func clearFormatting(in storage: NSMutableAttributedString, range: NSRange) {
        guard storage.length > 0, range.length > 0 else { return }
        let owner = storage.string as NSString
        let location = min(max(range.location, 0), owner.length - 1)
        let target = NSRange(location: location,
                             length: min(range.length, owner.length - location))
        guard target.length > 0 else { return }
        storage.addAttribute(.font, value: NoteTypography.bodyFont(), range: target)
        storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: target)
        storage.removeAttribute(.backgroundColor, range: target)
        storage.removeAttribute(.underlineStyle, range: target)
        storage.removeAttribute(.strikethroughStyle, range: target)
        storage.removeAttribute(.link, range: target)
        storage.removeAttribute(.baselineOffset, range: target)

        var cursor = target.location
        let stop = NSMaxRange(target)
        while cursor < owner.length {
            let paragraph = owner.paragraphRange(for: NSRange(location: cursor, length: 0))
            let style = NSMutableParagraphStyle()
            if let existing = storage.attribute(.paragraphStyle, at: paragraph.location,
                                                effectiveRange: nil) as? NSParagraphStyle {
                // Tables are structure, not styling. Lists/headings/indents are reset.
                style.textBlocks = existing.textBlocks.filter { $0 is NSTextTableBlock }
            }
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
            let next = NSMaxRange(paragraph)
            if next <= cursor || next >= stop { break }
            cursor = next
        }
    }
}

// MARK: - Attribute plumbing

extension NSMutableAttributedString {
    /// A mutable twin of the paragraph style at a location, never the shared original:
    /// mutating an `NSParagraphStyle` other than the one you own corrupts every run
    /// that still points at it.
    nonisolated func paragraphStyleCopy(at location: Int) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        guard location < length,
              let existing = attribute(.paragraphStyle, at: location, effectiveRange: nil)
                as? NSParagraphStyle else { return style }
        style.apply(from: existing)
        return style
    }
}

private extension NSMutableParagraphStyle {
    /// `NSMutableParagraphStyle` has no public copy constructor in this SDK, so every
    /// field is assigned; missing one here is how a toolbar action would silently
    /// flatten an indent or a tab stop.
    nonisolated func apply(from style: NSParagraphStyle) {
        alignment = style.alignment
        firstLineHeadIndent = style.firstLineHeadIndent
        headIndent = style.headIndent
        defaultTabInterval = style.defaultTabInterval
        lineSpacing = style.lineSpacing
        paragraphSpacing = style.paragraphSpacing
        paragraphSpacingBefore = style.paragraphSpacingBefore
        lineHeightMultiple = style.lineHeightMultiple
        minimumLineHeight = style.minimumLineHeight
        maximumLineHeight = style.maximumLineHeight
        hyphenationFactor = style.hyphenationFactor
        tabStops = style.tabStops
        textLists = style.textLists
        textBlocks = style.textBlocks
    }
}

extension NSColor {
    /// `alphaComponent(for:)` throws on a pattern colour, so the conversion is attempted
    /// rather than assumed.
    nonisolated var isEffectivelyClear: Bool {
        if self == NSColor.clear { return true }
        guard let rgb = usingColorSpace(.deviceRGB) else { return false }
        return rgb.alphaComponent < 0.02
    }

    /// Whether a foreground colour still means "the label colour of this appearance".
    /// Compared in deviceRGB because the same colour arrives as a different
    /// colorspace depending on who set it. Alpha is ignored and `.labelColor` counts
    /// too: it resolves to the same RGB with alpha 0.85, and treating that as a custom
    /// colour made every plain note typed in the editor look "rich" (an extra `.md`
    /// sidecar plus a 图文 badge on ordinary text).
    nonisolated var isEffectivelyTextColor: Bool {
        guard let a = usingColorSpace(.deviceRGB) else { return false }
        for reference in [NSColor.textColor, NSColor.labelColor] {
            guard let b = reference.usingColorSpace(.deviceRGB) else { continue }
            if abs(a.redComponent - b.redComponent) < 0.02
                && abs(a.greenComponent - b.greenComponent) < 0.02
                && abs(a.blueComponent - b.blueComponent) < 0.02 {
                return true
            }
        }
        return false
    }

    /// Stable `#RRGGBB` used by the Markdown/HTML export so text colour and highlight
    /// survive saving and reopening a rich note.
    nonisolated var hexRGBString: String? {
        guard let rgb = usingColorSpace(.sRGB) ?? usingColorSpace(.deviceRGB) else { return nil }
        let red = Int((min(max(rgb.redComponent, 0), 1) * 255).rounded())
        let green = Int((min(max(rgb.greenComponent, 0), 1) * 255).rounded())
        let blue = Int((min(max(rgb.blueComponent, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

/// An image attachment that remembers the bytes it was built from.
///
/// `NSTextAttachment` exposes `image`, `contents` and `fileWrapper` as mutually exclusive
/// views of one payload — measured here, assigning `image` to an attachment the HTML reader
/// built leaves `fileWrapper.regularFileContents` empty, and assigning the wrapper back
/// clears `image`. The layout needs the image and the Markdown writer needs the bytes, so the
/// payload is carried by this class instead: without it, an imported 2 MB JPEG would be
/// re-encoded to a much larger PNG by `attachmentPayload`'s image fallback the first time the
/// user typed a character into that note.
nonisolated final class NoteImageAttachment: NSTextAttachment {
    private var payload: Data
    private let fileExtension: String

    init(payload: Data, fileExtension: String) {
        self.payload = payload
        self.fileExtension = fileExtension
        super.init(data: payload, ofType: NoteImageAttachment.uti(for: fileExtension))
    }

    /// `initWithData:ofType:` is the superclass's designated initializer and AppKit builds
    /// attachments through it (its own copy path included), so a subclass that leaves it out
    /// dies at runtime with 「Use of unimplemented initializer 'init(data:ofType:)'」 — the
    /// payload is adopted from whatever bytes arrive.
    required init(data: Data, ofType uti: String) {
        let ext = NoteRichText.imageExtension(data)
            ?? (uti.lowercased().contains("jpeg") ? "jpg" : "png")
        payload = data
        fileExtension = ext
        super.init(data: data, ofType: uti)
    }

    required init?(coder: NSCoder) {
        payload = Data()
        fileExtension = "png"
        super.init(coder: coder)
        if let restored = super.fileWrapper?.regularFileContents, !restored.isEmpty {
            payload = restored
        }
    }

    private static func uti(for fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "jpg", "jpeg": return "public.jpeg"
        case "gif": return "com.compuserve.gif"
        case "tiff", "tif": return "public.tiff"
        case "webp": return "org.webmproject.webp"
        case "heic": return "public.heic"
        default: return "public.png"
        }
    }

    override var fileWrapper: FileWrapper? {
        get {
            guard !payload.isEmpty else { return nil }
            let wrapper = FileWrapper(regularFileWithContents: payload)
            wrapper.preferredFilename = "image.\(fileExtension)"
            return wrapper
        }
        set {
            guard let data = newValue?.regularFileContents, !data.isEmpty, data != payload else { return }
            payload = data
        }
    }

    /// `NSTextAttachment` has no overridable `copy(with:)` on this SDK (its `NSCopying`
    /// conformance comes through `NSObject`), so a copy made by AppKit itself may drop back to
    /// a plain attachment and lose the payload. Nothing here copies attachments — the editor
    /// mutates the storage, not the attachment — and the writer's image fallback covers the
    /// case if that ever changes.
}
