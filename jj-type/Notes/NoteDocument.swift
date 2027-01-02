//
//  NoteDocument.swift
//  jj-type
//
//  Export writers: rich body → Markdown, and Markdown → HTML.
//
//  Markdown is the PIVOT format on purpose. The HTML export is generated from the
//  same Markdown a note exports to, not from a second walk over the attributes, so
//  the two can never disagree about what a table or a checklist item was, and a
//  `.md` file imported back renders the same as the native note.
//
//  What this file encodes about the storage layer (all traced on this SDK):
//  * `NSTextTableBlock` is NOT a text attribute — it hangs off the paragraph style's
//    `textBlocks`, one block per cell, and a cell's text is that paragraph's range.
//    So a table is rebuilt by grouping paragraphs whose block shares the SAME
//    `NSTextTable` instance (`===`), laid out by `startingRow` / `startingColumn`.
//  * To-do markers are literal `☐` / `☑` characters, which map 1:1 onto GitHub's
//    `- [ ]` / `- [x]` and survive every writer here without a private attribute.
//  * An image is an attachment whose payload lives in `fileWrapper.regularFileContents`
//    after a round trip (`contents` reads back nil), so `NoteRichText.attachmentPayload`
//    is the only accessor used.
//

import AppKit

nonisolated enum NoteDocument {
    /// Formats offered on the 导出 menu. Markdown is the round-trip format: a bundle this
    /// app wrote re-imports with its folders, tables, images and checkbox states intact,
    /// because the reader path (`NoteDocument.htmlBody` → the HTML reader) is the same one
    /// the store uses to reopen a note.
    ///
    /// There is deliberately NO `.rtfd` case. This SDK cannot WRITE one — `data(from:)`
    /// with the RTFD document type drops every attachment (measured: 452 bytes for a body
    /// holding a 500 KB PNG), and `NSAttributedString` exposes no `writeURL`/RTFD writer on
    /// macOS. Reading `.rtfd`/`.rtf` still works, so those stay import-only formats in
    /// `NoteImport.supportedExtensions`.
    enum Format: String, CaseIterable, Sendable {
        case markdown
        case html
        case plainText

        var fileExtension: String {
            switch self {
            case .markdown: return "md"
            case .html: return "html"
            case .plainText: return "txt"
            }
        }

        var menuTitle: String {
            switch self {
            case .markdown: return "Markdown（.md，含图片）"
            case .html: return "网页（.html，含图片）"
            case .plainText: return "纯文本（.txt）"
            }
        }

        var typeIdentifier: String {
            switch self {
            case .markdown: return "net.daringfireball.markdown"
            case .html: return "public.html"
            case .plainText: return "public.plain-text"
            }
        }

        /// Markdown and HTML reference `assets/<n>.png`, so only they need a sidecar
        /// folder; TXT flattens an image to the word 「图片」 instead.
        var writesAssets: Bool { self == .markdown || self == .html }
    }

    // MARK: - Attributed → Markdown

    /// Renders one body as Markdown. `saveImage` receives the image bytes plus a
    /// suggested extension and returns the reference to write into the document (a
    /// relative `assets/…` path), or nil to leave the word 「图片」 behind — which is
    /// what the single-file and plain-text paths use.
    static func markdown(of attributed: NSAttributedString,
                         saveImage: ((Data, String) -> String?)?) -> String {
        let owner = attributed.string as NSString
        guard owner.length > 0 else { return "" }
        let cells = tableCells(in: attributed)
        var emittedTables = Set<ObjectIdentifier>()

        var lines: [String] = []
        var index = 0
        var orderedNumber = 0
        var lastIsList = false
        while index < owner.length {
            let paragraph = owner.paragraphRange(for: NSRange(location: index, length: 0))
            index = NSMaxRange(paragraph)

            if let table = tableOwning(paragraph, in: cells) {
                let key = ObjectIdentifier(table)
                if emittedTables.insert(key).inserted {
                    lines.append(contentsOf: renderTable(table, attributed: attributed,
                                                         cells: cells, saveImage: saveImage))
                    lines.append("")
                }
                continue
            }

            let style = attributed.attribute(.paragraphStyle, at: paragraph.location,
                                             effectiveRange: nil) as? NSParagraphStyle
            let font = attributed.attribute(.font, at: paragraph.location, effectiveRange: nil) as? NSFont
            let body = inlineMarkdown(in: attributed, range: paragraph, saveImage: saveImage)
            // `.whitespacesAndNewlines`, not `.whitespaces`: a paragraph range carries its
            // trailing `\n`, and leaving it inside every appended line doubled the separators
            // in the join — an exported list came out loose (one blank line per item).
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let depth = indentDepth(of: style)

            if trimmed.isEmpty {
                orderedNumber = 0
                // No blank line right after a list item: the reader gives every `<li>` its
                // own trailing paragraph, and exporting that gap turns a tight list into a
                // LOOSE one (GitHub/Typora then wrap each item in `<p>`).
                if !lastIsList,
                   attributed.attribute(.attachment, at: paragraph.location, effectiveRange: nil) == nil {
                    lines.append("")
                }
                continue
            }
            // `orderedNumber` may only be cleared by a paragraph that is NOT an ordered
            // item — clearing it before the marker lookup made every numbered item read
            // `startingItemNumber + 1 - 1`, so a 1/2/3 list exported as three `1.`s.
            if let checkbox = todoCheckbox(from: trimmed) {
                orderedNumber = 0
                lastIsList = true
                lines.append(String(repeating: "  ", count: depth) + checkbox)
                continue
            }
            if let level = NoteTypography.headingLevel(for: font) {
                orderedNumber = 0
                lastIsList = false
                lines.append(String(repeating: "#", count: level) + " " + trimmed)
                continue
            }
            if let marker = listMarker(of: style, runningNumber: &orderedNumber) {
                // `trimmed`, not `body`: a paragraph range carries its trailing newline, and
                // appending it doubled every separator the join already adds — which made an
                // imported list export as a LOOSE list (a blank line between every item).
                lastIsList = true
                lines.append(String(repeating: "  ", count: depth) + marker + " " + trimmed)
                continue
            }
            orderedNumber = 0
            lastIsList = false
            lines.append(escapeBlockPrefix(trimmed))
        }
        return collapseBlankLines(lines.joined(separator: "\n"))
    }

    /// Protects literal paragraph text that would otherwise be re-parsed as a list,
    /// checkbox or pipe table after the rich note is saved and reopened.
    private static func escapeBlockPrefix(_ line: String) -> String {
        if line.hasPrefix("|") && line.hasSuffix("|") {
            return "\\" + line
        }
        if line.hasPrefix("- ") || line.hasPrefix("+ ") || line.hasPrefix("- [ ] ")
            || line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") {
            return "\\" + line
        }
        var digits = ""
        var rest = Substring(line)
        while let first = rest.first, first.isNumber {
            digits.append(first)
            rest = rest.dropFirst()
        }
        if !digits.isEmpty, rest.hasPrefix(". ") {
            return digits + "\\" + String(rest)
        }
        return line
    }

    /// One paragraph's inline Markdown. Runs are walked per paragraph so emphasis,
    /// links and images keep their exact spans.
    private static func inlineMarkdown(in attributed: NSAttributedString,
                                       range: NSRange,
                                       saveImage: ((Data, String) -> String?)?) -> String {
        let owner = attributed.string as NSString
        var out = ""
        var location = range.location
        while location < NSMaxRange(range) {
            var effective = NSRange()
            let attributes = attributed.attributes(at: location, effectiveRange: &effective)
            let end = Swift.min(NSMaxRange(effective), NSMaxRange(range))
            let chunk = owner.substring(with: NSRange(location: location, length: end - location))
            location = end

            if let attachment = attributes[.attachment] as? NSTextAttachment {
                out += imageMarkdown(attachment, saveImage: saveImage)
                continue
            }
            let clean = chunk.replacingOccurrences(of: NoteTypography.attachmentCharacter, with: "")
            if clean.isEmpty { continue }
            out += emphasize(clean, attributes: attributes)
        }
        return out
    }

    private static func imageMarkdown(_ attachment: NSTextAttachment,
                                      saveImage: ((Data, String) -> String?)?) -> String {
        guard let saveImage,
              let payload = NoteRichText.attachmentPayload(attachment),
              let ext = attachment.imageExtension ?? NoteRichText.imageExtension(payload),
              let reference = saveImage(payload, ext) else { return "图片" }
        return "![图片](\(reference))"
    }

    /// Wraps a run in the markers its attributes imply. The URL form is checked before
    /// emphasis so a linked heading still reads as a link after re-import.
    private static func emphasize(_ text: String, attributes: [NSAttributedString.Key: Any]) -> String {
        var out = escapeMarkdown(text)
        guard !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return out }
        if let link = attributes[.link] {
            let url = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
            if !url.isEmpty { out = "[\(out)](\(url))" }
        }
        if (attributes[.strikethroughStyle] as? Int ?? 0) != 0 { out = "~~\(out)~~" }
        let font = attributes[.font] as? NSFont
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        // A heading font is bold BY CONSTRUCTION (`NoteTypography.headingFont`), so adding
        // `**` around a heading run exported `# **标题**` — the reader then showed the
        // asterisks as literal characters on the next open.
        let isHeading = NoteTypography.headingLevel(for: font) != nil
        if isMonospaced(font) {
            out = "`\(text)`"
        } else if isHeading {
            // size carries the level, emphasis carries nothing
        } else if traits.contains(.bold), traits.contains(.italic) { out = "***\(out)***" }
        else if traits.contains(.bold) { out = "**\(out)**" }
        else if traits.contains(.italic) { out = "*\(out)*" }
        // The HTML reader underlines every `<a>` it parses, so without the link check an
        // ordinary link exported as `<u>[标题](url)</u>` — noise in a file the user edits
        // elsewhere. A real underlined non-link run still gets the tag.
        if (attributes[.underlineStyle] as? Int ?? 0) != 0, attributes[.link] == nil {
            out = "<u>\(out)</u>"
        }
        // Colours are inline HTML spans so the note's Markdown opens in other tools
        // with the same text colour/highlight, and the HTML reader turns them back into
        // `.foregroundColor` / `.backgroundColor` on load. A link's accent colour is
        // already implied by the link itself, so don't wrap it in a redundant span.
        if let color = attributes[.foregroundColor] as? NSColor,
           attributes[.link] == nil,
           !color.isEffectivelyTextColor,
           let hex = color.hexRGBString {
            out = "<span style=\"color: \(hex)\">\(out)</span>"
        }
        if let background = attributes[.backgroundColor] as? NSColor,
           !background.isEffectivelyClear,
           let hex = background.hexRGBString {
            out = "<span style=\"background-color: \(hex)\">\(out)</span>"
        }
        return out
    }

    /// Whether a run came from `<code>`. `NSFontDescriptor.SymbolicTraits` has no
    /// `monospaced` member on this SDK, so the face name is what identifies Menlo /
    /// SF Mono / Courier, which is what the HTML reader hands back for a code span.
    private static func isMonospaced(_ font: NSFont?) -> Bool {
        guard let name = font?.fontName.lowercased() else { return false }
        return ["menlo", "mono", "courier", "consolas"].contains { name.contains($0) }
    }

    /// Only the characters that would change Markdown's meaning are escaped, so the
    /// file stays readable when someone opens it in an editor.
    private static func escapeMarkdown(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            if "\\".contains(character) || "*[].`_~#|<>".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    // MARK: - Lists / to-dos / indents

    private static func listMarker(of style: NSParagraphStyle?, runningNumber: inout Int) -> String? {
        guard let list = style?.textLists.first else { return nil }
        switch list.markerFormat {
        case .disc, .circle, .hyphen, .square:
            runningNumber = 0
            return "-"
        case .decimal:
            runningNumber += 1
            return "\(list.startingItemNumber + runningNumber - 1)."
        default:
            return "-"
        }
    }

    private static func indentDepth(of style: NSParagraphStyle?) -> Int {
        guard let style, style.textLists.isEmpty else { return 0 }
        return Swift.min(4, Int((style.headIndent / 20).rounded()))
    }

    private static func todoCheckbox(from text: String) -> String? {
        if text.hasPrefix(NoteTypography.todoOpen) {
            return "- [ ] " + String(text.dropFirst(NoteTypography.todoOpen.count))
        }
        if text.hasPrefix(NoteTypography.todoDone) {
            return "- [x] " + String(text.dropFirst(NoteTypography.todoDone.count))
        }
        return nil
    }

    private static func collapseBlankLines(_ text: String) -> String {
        var out = text
        while out.contains("\n\n\n") { out = out.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        while out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    // MARK: - Tables

    struct TableCell {
        let table: NSTextTable
        let row: Int
        let column: Int
        let range: NSRange
    }

    private static func tableCells(in attributed: NSAttributedString) -> [TableCell] {
        guard attributed.length > 0 else { return [] }
        var cells: [TableCell] = []
        attributed.enumerateAttribute(.paragraphStyle,
                                     in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle else { return }
            for case let block as NSTextTableBlock in style.textBlocks {
                cells.append(TableCell(table: block.table, row: block.startingRow,
                                       column: block.startingColumn, range: range))
            }
        }
        return cells
    }

    private static func tableOwning(_ paragraph: NSRange, in cells: [TableCell]) -> NSTextTable? {
        cells.first { $0.range.location == paragraph.location }?.table
    }

    /// GitHub pipe table. A header row is mandatory in Markdown, so the first row of
    /// the grid becomes it even when the note's table has no header concept.
    private static func renderTable(_ table: NSTextTable,
                                    attributed: NSAttributedString,
                                    cells: [TableCell],
                                    saveImage: ((Data, String) -> String?)?) -> [String] {
        let mine = cells.filter { $0.table === table }
        guard !mine.isEmpty else { return [] }
        let rows = (mine.map(\.row).max() ?? 0) + 1
        let columns = max((mine.map(\.column).max() ?? 0) + 1, table.numberOfColumns)
        var grid = Array(repeating: Array(repeating: "", count: columns), count: rows)
        for cell in mine {
            guard cell.row < rows, cell.column < columns else { continue }
            // Keep inline emphasis, links and images in cells. Escaping `|` happens in
            // inlineMarkdown, and the HTML reader splits only UNESCAPED pipes below.
            var text = inlineMarkdown(in: attributed, range: cell.range, saveImage: saveImage)
                .replacingOccurrences(of: NoteTypography.attachmentCharacter, with: "图片")
                .replacingOccurrences(of: "\n", with: " ")
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            grid[cell.row][cell.column] = text
        }
        var lines: [String] = []
        for (index, row) in grid.enumerated() {
            lines.append("| " + row.map { $0.isEmpty ? " " : $0 }.joined(separator: " | ") + " |")
            if index == 0 {
                lines.append("|" + Array(repeating: " --- ", count: columns).joined(separator: "|") + "|")
            }
        }
        return lines
    }

    // MARK: - Markdown → HTML

    /// A standalone page: escaped text plus the inline subset the writer can produce.
    /// Block-level HTML (`<u>`) passes through because the writer emits it itself.
    static func html(markdown: String, title: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapeHTML(title))</title>
        <style>\(htmlStyle)</style></head>
        <body>
        \(htmlBody(markdown: markdown))
        </body></html>
        """
    }

    /// The same rendering without the page frame, for one note inside a bundle.
    static func htmlBody(markdown: String) -> String {
        var out: [String] = []
        var list: String?
        var table: [[String]] = []

        func closeList() {
            if let kind = list { out.append("</\(kind)>"); list = nil }
        }
        func flushTable() {
            guard !table.isEmpty else { return }
            var html = "<table>"
            for (index, row) in table.enumerated() {
                let tag = index == 0 ? "th" : "td"
                // Empty cells need NBSP: the HTML reader drops an entirely empty table
                // (and its row/column geometry) when every cell is an empty element.
                html += "<tr>" + row.map { cell in
                    let content = inlineHTML(cell)
                    return "<\(tag)>\(content.isEmpty ? "&nbsp;" : content)</\(tag)>"
                }.joined() + "</tr>"
            }
            html += "</table>"
            out.append(html)
            table = []
        }

        for rawLine in markdown.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("|") && line.hasSuffix("|") {
                closeList()
                let cells = markdownTableCells(line)
                // A separator row must contain at least one '-'. Treating a row of
                // EMPTY cells as syntax deleted every blank table row on a round trip;
                // a freshly inserted, not-yet-filled table then reopened as no table.
                let isSeparator = cells.contains(where: { $0.contains("-") })
                    && cells.allSatisfy({ $0.replacingOccurrences(of: ":", with: "")
                    .replacingOccurrences(of: "-", with: "")
                    .replacingOccurrences(of: " ", with: "").isEmpty })
                if isSeparator { continue }
                table.append(cells)
                continue
            }
            flushTable()
            if line.isEmpty { closeList(); continue }
            if let level = headingLevel(line) {
                closeList()
                out.append("<h\(level)>\(inlineHTML(String(line.dropFirst(level + 1))))</h\(level)>")
                continue
            }
            if let item = listItem(line) {
                let kind = item.ordered ? "ol" : "ul"
                if list != kind { closeList(); out.append("<\(kind)>"); list = kind }
                // The checkbox is LITERAL TEXT, not `<input>`: the HTML reader drops form
                // controls entirely (measured — a `<input type=checkbox checked>` item
                // imports as its text alone), so a `<input>` marker would silently turn
                // every imported to-do into an ordinary bullet. `☐`/`☑` are what
                // `NoteTypography` uses natively, so they also survive the walk back out.
                let marker: String
                switch item.checkbox {
                case .some(true): marker = NoteTypography.todoDone
                case .some(false): marker = NoteTypography.todoOpen
                case nil: marker = ""
                }
                out.append("<li class=\"todo\">\(marker)\(inlineHTML(item.text))</li>")
                continue
            }
            // `> quote` and `---` stay LITERAL paragraph text on purpose. The reader turns a
            // real `<blockquote>` into an indent the markdown writer cannot tell from a nested
            // list, and an `<hr>` into an empty paragraph, so both would silently change shape
            // on the round trip; as text they re-parse identically in every Markdown tool.
            closeList()
            out.append("<p>\(inlineHTML(line))</p>")
        }
        flushTable()
        closeList()
        return out.joined(separator: "\n")
    }

    /// Splits a pipe-table row without treating `\|` as a delimiter. The backslash is
    /// kept in the cell so `inlineHTML`'s unescape pass can restore the literal pipe.
    private static func markdownTableCells(_ line: String) -> [String] {
        var fields: [String] = []
        var field = ""
        var escaped = false
        for character in line {
            if escaped {
                field.append(character)
                escaped = false
            } else if character == "\\" {
                field.append(character)
                escaped = true
            } else if character == "|" {
                fields.append(field)
                field = ""
            } else {
                field.append(character)
            }
        }
        fields.append(field)
        if fields.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            fields.removeFirst()
        }
        if fields.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            fields.removeLast()
        }
        return fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...3).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return hashes
    }

    private struct ListItem {
        let ordered: Bool
        let checkbox: Bool?
        let text: String
    }

    private static func listItem(_ line: String) -> ListItem? {
        for prefix in ["- [ ] ", "* [ ] ", "+ [ ] "] where line.hasPrefix(prefix) {
            return ListItem(ordered: false, checkbox: false,
                            text: String(line.dropFirst(prefix.count)))
        }
        for prefix in ["- [x] ", "* [x] ", "+ [x] ", "- [X] ", "* [X] ", "+ [X] "] where line.hasPrefix(prefix) {
            return ListItem(ordered: false, checkbox: true,
                            text: String(line.dropFirst(prefix.count)))
        }
        for prefix in ["- ", "* ", "+ "] where line.hasPrefix(prefix) {
            return ListItem(ordered: false, checkbox: nil, text: String(line.dropFirst(2)))
        }
        var digits = ""
        var rest = Substring(line)
        while let first = rest.first, first.isNumber {
            digits.append(first)
            rest = rest.dropFirst()
        }
        if !digits.isEmpty, rest.hasPrefix(". ") {
            return ListItem(ordered: true, checkbox: nil,
                            text: String(rest.dropFirst(2)))
        }
        return nil
    }

    /// Inline conversion, run through a tiny regex chain. Everything is escaped first,
    /// so a note containing `<script>` can never become live markup in the export.
    private static func inlineHTML(_ raw: String) -> String {
        // Hide user-escaped punctuation behind private-use tokens before any regex or
        // HTML-tag restoration runs. Without this `\[x\](y)` still matched the link
        // regex and literal `<u>`/span text was unescaped into live tags.
        let protected = protectMarkdownEscapes(raw)
        var text = escapeHTML(protected)
        // Un-escape the tags this writer emits itself (`<u>`) — they were produced by
        // `emphasize`, never by user text.
        text = text.replacingOccurrences(of: "&lt;u&gt;", with: "<u>")
            .replacingOccurrences(of: "&lt;/u&gt;", with: "</u>")
        // Restore only the colour spans this writer emitted (encoded as escaped literal
        // HTML in Markdown). User-typed text stays escaped by `escapeHTML`.
        text = restoreColorSpans(text)
        // `$0[0]` is the WHOLE match in `replace`, so the capture groups start at index 1 —
        // using `$0[0]` here put the markers back inside the tag it had just stripped
        // (`<strong>**粗体**</strong>`), which the reader then showed as literal asterisks.
        text = replace(text, #"!\[(.*?)]\((.*?)\)"#) { "<img src=\"\($0[2])\" alt=\"\(unmarkdown($0[1]))\">" }
        text = replace(text, #"\[(.*?)]\((.*?)\)"#) { "<a href=\"\($0[2])\">\(unmarkdown($0[1]))</a>" }
        text = replace(text, #"***(.+?)***"#) { "<strong><em>\(unmarkdown($0[1]))</em></strong>" }
        text = replace(text, #"\*\*(.+?)\*\*"#) { "<strong>\(unmarkdown($0[1]))</strong>" }
        text = replace(text, #"(?<!\*)\*(?!\*)(.+?)(?<!\*)\*(?!\*)"#) { "<em>\(unmarkdown($0[1]))</em>" }
        text = replace(text, #"~~(.+?)~~"#) { "<s>\(unmarkdown($0[1]))</s>" }
        text = replace(text, #"`(.+?)`"#) { "<code>\(unmarkdown($0[1]))</code>" }
        return restoreProtectedEscapes(unmarkdown(text))
    }

    /// Backslash escapes emitted by `escapeMarkdown` become private-use tokens so
    /// later regex passes cannot reinterpret literal user text as Markdown/HTML.
    private static func protectMarkdownEscapes(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count,
               scalars[index + 1].value >= 32, scalars[index + 1].value <= 126,
               let placeholder = UnicodeScalar(0xE100 + scalars[index + 1].value) {
                out.append(placeholder)
                index += 2
            } else {
                out.append(scalar)
                index += 1
            }
        }
        return String(out)
    }

    private static func restoreProtectedEscapes(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value >= 0xE100, value <= 0xE17F,
               let restored = UnicodeScalar(UInt32(value - 0xE100)) {
                if restored == "<" {
                    out.append(contentsOf: "&lt;".unicodeScalars)
                } else if restored == ">" {
                    out.append(contentsOf: "&gt;".unicodeScalars)
                } else {
                    out.append(restored)
                }
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Turns the escaped form of our generated `<span style="color: #RRGGBB">` /
    /// `<span style="background-color: #RRGGBB">` markers back into live HTML before
    /// the HTML reader sees the fragment.
    private static func restoreColorSpans(_ text: String) -> String {
        let pattern = "&lt;span style=&quot;(color|background-color): (#[0-9A-Fa-f]{6})&quot;&gt;"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return expression.stringByReplacingMatches(in: text, range: range,
                                                   withTemplate: "<span style=\"$1: $2\">")
            .replacingOccurrences(of: "&lt;/span&gt;", with: "</span>")
    }

    /// Undoes `escapeMarkdown` for text that is now inside a tag.
    private static func unmarkdown(_ text: String) -> String {
        var out = ""
        var escaping = false
        for character in text {
            if escaping {
                out.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                out.append(character)
            }
        }
        return out
    }

    private static func replace(_ text: String, _ pattern: String,
                                _ transform: ([String]) -> String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let owner = text as NSString
        var out = ""
        var cursor = 0
        expression.enumerateMatches(in: text, range: NSRange(location: 0, length: owner.length)) { match, _, _ in
            guard let match else { return }
            out += owner.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            cursor = NSMaxRange(match.range)
            var groups: [String] = []
            for group in 0..<match.numberOfRanges {
                let range = match.range(at: group)
                groups.append(range.location == NSNotFound ? "" : owner.substring(with: range))
            }
            out += transform(groups)
        }
        out += owner.substring(from: cursor)
        return out
    }

    static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let htmlStyle = """
    :root { color-scheme: light dark }
    body { font: 15px/1.7 -apple-system, "PingFang SC", "Helvetica Neue", sans-serif;
           margin: 0 auto; padding: 32px 20px 64px; max-width: 760px; }
    h1 { font-size: 24px; margin: 28px 0 12px } h2 { font-size: 19px; margin: 24px 0 10px }
    h3 { font-size: 16px; margin: 20px 0 8px }
    p { margin: 8px 0 }
    ul, ol { margin: 8px 0; padding-left: 24px }
    li.todo { list-style: none; margin-left: -20px }
    li.todo input { margin-right: 6px }
    li.done { color: #8a8a8e; text-decoration: line-through }
    table { border-collapse: collapse; margin: 14px 0; width: 100% }
    th, td { border: 1px solid rgba(128,128,128,.45); padding: 6px 8px; text-align: left;
             font-size: 14px; vertical-align: top }
    th { background: rgba(128,128,128,.14) }
    img { max-width: 100%; height: auto; border-radius: 6px; margin: 6px 0 }
    code { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 13px;
           background: rgba(128,128,128,.16); padding: 1px 4px; border-radius: 4px }
    a { color: #6750A4 }
    .note { border-bottom: 1px solid rgba(128,128,128,.28); padding-bottom: 18px; margin-bottom: 18px }
    .note-title { font-size: 20px; font-weight: 600; margin: 0 0 4px }
    .note-meta { font-size: 12px; color: #8a8a8e; margin-bottom: 10px }
    .empty { color: #8a8a8e }
    """
}

private extension NSTextAttachment {
    /// `fileType` after an RTFD round trip is a UTI (`public.png`), not an extension,
    /// so the mapping is substring-based and falls back to the wrapper's filename.
    nonisolated var imageExtension: String? {
        if let preferred = fileWrapper?.preferredFilename.flatMap({ $0.split(separator: ".").last }) {
            return String(preferred).lowercased()
        }
        guard let type = fileType?.lowercased() else { return nil }
        if type.contains("jpeg") || type.contains("jpg") { return "jpg" }
        if type.contains("png") { return "png" }
        if type.contains("gif") { return "gif" }
        if type.contains("tiff") { return "tiff" }
        if type.contains("webp") { return "webp" }
        if type.contains("heic") { return "heic" }
        return nil
    }
}
