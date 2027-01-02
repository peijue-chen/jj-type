//
//  NoteFormatToolbar.swift
//  jj-type
//
//  The 笔记 format bar: the row of controls above the body that makes the rich structures
//  reachable. It is a dumb view on purpose — every mutation goes into the `NSTextView`'s own
//  storage through `shouldChangeText` / `didChangeText`, so the change lands in the text
//  view's undo stack (⌘Z after a bold click is expected behaviour, not a courtesy) and the
//  controller's debounced save fires from the same `NSText.didChangeNotification` that typing
//  does. A toolbar that edited a private copy of the body would be the notes-module version of
//  the bug that made the old HUD write-once.
//
//  Two rules the whole file follows:
//
//  * **Paragraph-scoped commands take every paragraph the selection touches.** A heading, list
//    or to-do click in the middle of a multi-paragraph selection applies to all of them, which
//    is what every Mac editor does; acting on the first paragraph only reads as a dead button.
//  * **State is read back, never remembered.** `refreshState()` derives the on/off tint from
//    the attributes at the insertion point, so a ⌘Z, a paste, or arrowing into a heading
//    repaints the bar correctly without the toolbar keeping a model of its own.
//

import AppKit

@MainActor
final class NoteFormatToolbar: NSView {
    /// The editor this bar drives. Weak: the text view is owned by the controller's scroll
    /// view, and a strong reference would keep a closed window's storage alive.
    weak var textView: NSTextView?
    /// Fires after any mutation the bar made, so the controller schedules the save and
    /// refreshes the row preview.
    var onChanged: (() -> Void)?
    /// The controller owns image bytes (it knows the pane width and the store's attachment
    /// folder), so 图片 hands the picked data over instead of inserting it here.
    var onPickImage: (() -> Void)?
    /// Same reason for the caret's display width, which the bar cannot measure.
    var displayWidth: () -> CGFloat = { NoteRichText.nominalAttachmentWidth }

    private let stack = NSStackView()
    private var boldButton = NSButton()
    private var italicButton = NSButton()
    private var underlineButton = NSButton()
    private var strikeButton = NSButton()
    private var headingButtons: [Int: NSButton] = [:]
    private var bodyButton = NSButton()
    private var bulletButton = NSButton()
    private var numberedButton = NSButton()
    private var todoButton = NSButton()
    private var colorButton = NSButton()
    private var highlightButton = NSButton()
    private var tableButton = NSButton()
    private var linkButton = NSButton()
    private var imageButton = NSButton()
    private var clearButton = NSButton()
    /// Which attribute the shared colour panel is about to write. `NSColorPanel` is a single
    /// app-wide window, so the mode has to live here rather than in its `tag`.
    private var colourTarget: ColourTarget = .text
    private var colourObserver: (any NSObjectProtocol)?
    /// True only while the colour panel was opened from this toolbar. The panel is
    /// app-wide and modeless; another feature's panel session must not paint this note.
    private var ownsColourPanel = false

    private enum ColourTarget { case text, highlight }

    /// Height of the bar; the controller pins the body under it with this constant.
    static let height: CGFloat = 30

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        build()
    }

    // MARK: - Construction

    private func build() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.controlColor.withAlphaComponent(0.6).cgColor

        stack.orientation = .horizontal
        stack.spacing = 2
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])

        headingButtons[1] = makeTitle("H1", toolTip: "一级标题", action: #selector(headingClicked(_:)))
        headingButtons[2] = makeTitle("H2", toolTip: "二级标题", action: #selector(headingClicked(_:)))
        headingButtons[3] = makeTitle("H3", toolTip: "三级标题", action: #selector(headingClicked(_:)))
        bodyButton = makeIcon("textformat", toolTip: "正文", action: #selector(bodyClicked))
        boldButton = makeIcon("bold", toolTip: "加粗（⌘B）", action: #selector(toggleBold))
        italicButton = makeIcon("italic", toolTip: "斜体（⌘I）", action: #selector(toggleItalic))
        underlineButton = makeIcon("underline", toolTip: "下划线（⌘U）", action: #selector(toggleUnderline))
        strikeButton = makeIcon("strikethrough", toolTip: "删除线（⌘⇧X）", action: #selector(toggleStrike))
        colorButton = makeIcon("paintbrush.fill", toolTip: "文字颜色", action: #selector(pickColour))
        highlightButton = makeIcon("highlighter", toolTip: "高亮", action: #selector(pickHighlight))
        bulletButton = makeIcon("list.bullet", toolTip: "无序列表", action: #selector(toggleBullet))
        numberedButton = makeIcon("list.number", toolTip: "有序列表", action: #selector(toggleNumbered))
        todoButton = makeIcon("checklist", toolTip: "待办项", action: #selector(toggleTodo))
        tableButton = makeIcon("tablecells", toolTip: "表格", action: #selector(tableClicked))
        linkButton = makeIcon("link", toolTip: "添加 / 编辑链接（⌘K）", action: #selector(linkClicked))
        imageButton = makeIcon("photo", toolTip: "插入图片", action: #selector(imageClicked))
        clearButton = makeIcon("eraser.line.dashed", toolTip: "清除格式", action: #selector(clearFormattingClicked))

        for button in [bodyButton, boldButton, italicButton, underlineButton, strikeButton,
                       colorButton, highlightButton, bulletButton, numberedButton, todoButton,
                       tableButton, linkButton, imageButton, clearButton] {
            button.target = self
        }

        stack.addArrangedSubview(headingButtons[1]!)
        stack.addArrangedSubview(headingButtons[2]!)
        stack.addArrangedSubview(headingButtons[3]!)
        stack.addArrangedSubview(bodyButton)
        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(boldButton)
        stack.addArrangedSubview(italicButton)
        stack.addArrangedSubview(underlineButton)
        stack.addArrangedSubview(strikeButton)
        stack.addArrangedSubview(colorButton)
        stack.addArrangedSubview(highlightButton)
        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(bulletButton)
        stack.addArrangedSubview(numberedButton)
        stack.addArrangedSubview(todoButton)
        stack.addArrangedSubview(tableButton)
        stack.addArrangedSubview(separator())
        stack.addArrangedSubview(linkButton)
        stack.addArrangedSubview(imageButton)
        stack.addArrangedSubview(clearButton)

        // The colour panel is app-wide and modeless, so the write happens in its callback
        // rather than in an action: the user can keep the panel open and change their mind
        // about text vs highlight by clicking either button again.
        installColourObserver()
    }

    /// Called by the controller on every present. The observer is torn down on window
    /// close, so reopening the notes window must re-arm it or the colour buttons go dead.
    func activate() {
        installColourObserver()
    }

    private func installColourObserver() {
        guard colourObserver == nil else { return }
        colourObserver = NotificationCenter.default.addObserver(
            forName: NSColorPanel.colorDidChangeNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            // The notification's object is the panel, but fall back to the shared panel
            // in case AppKit posts it with a nil/system object on this OS version.
            let panel = (note.object as? NSColorPanel) ?? NSColorPanel.shared
            Task { @MainActor in self.applyColour(panel.color) }
        }
    }

    private func makeIcon(_ symbol: String, toolTip: String, action: Selector) -> NSButton {
        let button = Theme.iconButton(symbol: symbol, toolTip: toolTip)
        button.action = action
        button.imageScaling = .scaleNone
        return button
    }

    /// H1–H3 are letters, not glyphs, so they get a fixed 24 pt slot instead of an icon.
    private func makeTitle(_ title: String, toolTip: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.font = .systemFont(ofSize: 11, weight: .semibold)
        button.isBordered = false
        button.bezelStyle = .inline
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 20),
        ])
        return button
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 16),
            box.widthAnchor.constraint(equalToConstant: 1),
        ])
        return box
    }

    // MARK: - State

    /// Whether the body exists at all: with no note open the bar reads as disabled instead of
    /// doing nothing on click.
    func setEnabled(_ enabled: Bool) {
        alphaValue = enabled ? 1 : 0.4
        for view in stack.arrangedSubviews {
            (view as? NSButton)?.isEnabled = enabled
        }
    }

    /// Re-reads the insertion point and paints the toggles. Called on every selection change,
    /// after every bar action, and after a body load.
    func refreshState() {
        guard let textView, let storage = textView.textStorage else { return }
        // `attributes(at:)` throws `NSRangeException` when the index equals the length, and a
        // caret in an EMPTY body — or parked at the very end of one — is exactly that index.
        // That is the normal state right after a note is created or cleared, so an empty body
        // clears the bar and a trailing caret probes the character before it.
        guard storage.length > 0 else {
            for button in allStateButtons { tint(button, on: false) }
            return
        }
        let selected = textView.selectedRange()
        let location = min(max(selected.location, 0), storage.length - 1)
        let clamped = NSRange(location: location, length: min(selected.length, storage.length - location))
        let range = effectiveRange(clamped, in: storage)
        let attributes = storage.attributes(at: range.location, effectiveRange: nil)
        let font = attributes[.font] as? NSFont
        let traits = font?.fontDescriptor.symbolicTraits ?? []
        let style = attributes[.paragraphStyle] as? NSParagraphStyle
        let multi = paragraphRanges(range, in: storage).count > 1

        tint(boldButton, on: traits.contains(.bold))
        tint(italicButton, on: traits.contains(.italic))
        tint(underlineButton, on: (attributes[.underlineStyle] as? Int ?? 0) != 0)
        tint(strikeButton, on: (attributes[.strikethroughStyle] as? Int ?? 0) != 0)
        tint(linkButton, on: attributes[.link] != nil)
        tint(imageButton, on: attributes[.attachment] != nil)

        let level = NoteTypography.headingLevel(for: font)
        for (index, button) in headingButtons { tint(button, on: level == index && !multi) }
        tint(bodyButton, on: level == nil && !multi)

        switch NoteRichText.currentListKind(of: style) {
        case .bullet: tint(bulletButton, on: true); tint(numberedButton, on: false)
        case .numbered: tint(bulletButton, on: false); tint(numberedButton, on: true)
        case .none: tint(bulletButton, on: false); tint(numberedButton, on: false)
        }
        let paragraphs = paragraphRanges(range, in: storage)
        tint(todoButton, on: !paragraphs.isEmpty && paragraphs.allSatisfy {
            NoteRichText.isTodoLine((storage.string as NSString).substring(with: $0))
        })
        tint(tableButton, on: NoteRichText.tableRanges(in: storage).contains { overlaps($0, range) })
    }

    /// Every button whose tint mirrors the caret's state. An empty body has to clear ALL of
    /// them, or a bar left over from a bold note keeps showing 加粗 over a blank one.
    private var allStateButtons: [NSButton] {
        [bodyButton, boldButton, italicButton, underlineButton, strikeButton, bulletButton,
         numberedButton, todoButton, tableButton, linkButton, imageButton] + headingButtons.values
    }

    private func tint(_ button: NSButton, on: Bool) {
        button.contentTintColor = on ? Theme.accent : .secondaryLabelColor
    }

    // MARK: - Editing plumbing

    /// The single mutation path. `shouldChangeText` is what puts the edit in the text view's
    /// undo manager and honours `isEditable` / a delegate veto; `didChangeText` is what makes
    /// the controller's debounced save fire, exactly as typing does.
    private func mutate(_ block: (NSMutableAttributedString, NSRange) -> Void) {
        guard let textView, let storage = textView.textStorage else { return }
        // Attribute commands have nothing to act on in an empty body, and every range
        // helper below would index past the end of storage.
        guard storage.length > 0 else { return }
        let selected = textView.selectedRange()
        guard NSMaxRange(selected) <= storage.length else { return }
        guard textView.shouldChangeText(in: selected, replacementString: "") else { return }
        block(storage, selected)
        textView.didChangeText()
        refreshState()
        onChanged?()
    }

    /// A valid non-empty target for an attribute toggle. A bare caret at the very end of
    /// the body has no character after it (index == length is out of bounds), and an
    /// empty body has none at all: the first styles the character before the caret, the
    /// second returns nil instead of throwing NSRangeException.
    private func styleTarget(_ selected: NSRange, in storage: NSMutableAttributedString) -> NSRange? {
        guard storage.length > 0 else { return nil }
        let range = effectiveRange(selected, in: storage)
        if range.length > 0 { return range }
        let location = min(max(range.location, 0), storage.length - 1)
        return NSRange(location: location, length: 1)
    }

    /// A bare insertion point inside a word still means "bold this word", which is what every
    /// Mac editor does and what makes ⌘B feel alive instead of requiring a selection.
    private func effectiveRange(_ selected: NSRange, in storage: NSMutableAttributedString) -> NSRange {
        guard selected.length == 0, selected.location < storage.length else { return selected }
        let text = storage.string as NSString
        var start = selected.location
        while start > 0, !isBoundary(text.character(at: start - 1)) { start -= 1 }
        var end = selected.location
        while end < text.length, !isBoundary(text.character(at: end)) { end += 1 }
        return end > start ? NSRange(location: start, length: end - start) : selected
    }

    /// Word characters are letters and digits only. CJK counts as a boundary here, which is
    /// right for ⌘B at a bare caret: an ideograph run has no word to expand to, so the command
    /// falls back to the single character under the insertion point.
    private func isBoundary(_ code: unichar) -> Bool {
        guard let scalar = UnicodeScalar(code) else { return true }
        // `CharacterSet.alphanumerics` includes Han / Kana / Hangul, whose sentences have
        // no spaces; without this check a caret inside 「你好世界」 styled the whole line.
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF:
            return true
        default:
            return !CharacterSet.alphanumerics.contains(scalar)
        }
    }

    /// Every paragraph the range touches, so a structure command covers a multi-line selection.
    private func paragraphRanges(_ range: NSRange, in storage: NSMutableAttributedString) -> [NSRange] {
        let text = storage.string as NSString
        guard storage.length > 0, text.length > 0 else { return [] }
        var location = min(max(range.location, 0), text.length)
        // A caret sitting right after the last character belongs to the LAST paragraph;
        // `paragraphRange(for:)` at `length` is out of bounds and used to make every
        // paragraph command a silent no-op at the end of the body.
        if range.length == 0, location == text.length { location = text.length - 1 }
        let length = min(range.length, text.length - location)
        var out: [NSRange] = []
        var cursor = location
        let stop = max(location + length, location + 1)
        while cursor < stop, cursor < text.length {
            let paragraph = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            if paragraph.length == 0 { break }
            out.append(paragraph)
            let next = NSMaxRange(paragraph)
            if next <= cursor { break }
            cursor = next
        }
        return out
    }

    private func paragraphRange(_ range: NSRange, in storage: NSMutableAttributedString) -> NSRange {
        let text = storage.string as NSString
        guard text.length > 0 else { return NSRange(location: 0, length: 0) }
        let location = min(max(range.location, 0), text.length - 1)
        return text.paragraphRange(for: NSRange(location: location, length: 0))
    }

    /// `NSRange.intersects` is unavailable on this SDK's Foundation, so overlap goes through
    /// the intersection range. A zero-length caret counts as inside the other range.
    private func overlaps(_ lhs: NSRange, _ rhs: NSRange) -> Bool {
        if lhs.length == 0 { return NSLocationInRange(lhs.location, rhs) }
        return NSIntersectionRange(lhs, rhs).length > 0
    }

    /// Toggle a trait across a run: off when the whole range already carries it, on otherwise
    /// — the behaviour people expect from a toolbar button pressed twice.
    private func toggleTrait(_ key: NSAttributedString.Key, _ value: Int,
                             in range: NSRange, storage: NSMutableAttributedString) {
        let target = range
        var allOn = true
        storage.enumerateAttribute(key, in: target) { existing, _, stop in
            if (existing as? Int ?? 0) & value == 0 {
                allOn = false
                stop.pointee = true
            }
        }
        if allOn {
            storage.removeAttribute(key, range: target)
        } else {
            storage.addAttribute(key, value: value, range: target)
        }
    }


    // MARK: - Actions

    @objc func toggleBold() {
        mutate { storage, range in
            guard let target = styleTarget(range, in: storage) else { return }
            // Mixed selection: only turn the trait OFF when the WHOLE target has it.
            // Reading just the first run turned a partly-bold range plain.
            var allOn = true
            storage.enumerateAttribute(.font, in: target) { value, _, stop in
                let font = value as? NSFont ?? NoteTypography.bodyFont()
                if !font.fontDescriptor.symbolicTraits.contains(.bold) {
                    allOn = false
                    stop.pointee = true
                }
            }
            storage.enumerateAttribute(.font, in: target) { value, run, _ in
                let font = value as? NSFont ?? NoteTypography.bodyFont()
                storage.addAttribute(.font, value: font.strikingBold(!allOn), range: run)
            }
        }
    }

    @objc func toggleItalic() {
        mutate { storage, range in
            guard let target = styleTarget(range, in: storage) else { return }
            var allOn = true
            storage.enumerateAttribute(.font, in: target) { value, _, stop in
                let font = value as? NSFont ?? NoteTypography.bodyFont()
                if !font.fontDescriptor.symbolicTraits.contains(.italic) {
                    allOn = false
                    stop.pointee = true
                }
            }
            storage.enumerateAttribute(.font, in: target) { value, run, _ in
                let font = value as? NSFont ?? NoteTypography.bodyFont()
                storage.addAttribute(.font, value: font.strikingItalic(!allOn), range: run)
            }
        }
    }

    @objc func toggleUnderline() {
        mutate { storage, range in
            guard let target = styleTarget(range, in: storage) else { return }
            toggleTrait(.underlineStyle, NSUnderlineStyle.single.rawValue,
                        in: target, storage: storage)
        }
    }

    @objc func toggleStrike() {
        mutate { storage, range in
            guard let target = styleTarget(range, in: storage) else { return }
            toggleTrait(.strikethroughStyle, NSUnderlineStyle.single.rawValue,
                        in: target, storage: storage)
        }
    }

    @objc private func headingClicked(_ sender: NSButton) {
        let level = headingButtons.first { $0.value == sender }?.key ?? 1
        applyHeading(level)
    }

    @objc private func bodyClicked() { applyHeading(nil) }

    func applyHeading(_ level: Int?) {
        mutate { storage, range in
            let paragraphs = paragraphRanges(range, in: storage)
            guard !paragraphs.isEmpty else { return }
            // Clicking the heading style already in use returns to 正文, matching
            // Apple Notes' toggle buttons (mixed/body selections apply `level`).
            var targetLevel = level
            if let level {
                let already = paragraphs.allSatisfy { paragraph in
                    let font = storage.attribute(.font, at: paragraph.location,
                                                 effectiveRange: nil) as? NSFont
                    return NoteTypography.headingLevel(for: font) == level
                }
                if already { targetLevel = nil }
            }
            for paragraph in paragraphs {
                NoteRichText.applyHeading(to: storage, range: paragraph, level: targetLevel)
            }
        }
    }

    @objc func toggleBullet() { applyList(.bullet) }
    @objc func toggleNumbered() { applyList(.numbered) }

    func applyList(_ kind: NoteRichText.ListKind) {
        mutate { storage, range in
            let paragraphs = paragraphRanges(range, in: storage)
            guard !paragraphs.isEmpty else { return }
            let already = paragraphs.allSatisfy {
                NoteRichText.currentListKind(of: storage.paragraphStyleCopy(at: $0.location)) == kind
            }
            for paragraph in paragraphs {
                NoteRichText.applyList(to: storage, paragraphRange: paragraph, kind: already ? .none : kind)
            }
        }
    }

    @objc func toggleTodo() {
        // Remember where the caret sat inside its paragraph BEFORE the marker is added
        // or removed, so it can be shifted by the same delta afterwards. Re-clamping
        // the old raw offset kept it two characters early (right after the new ☐).
        var anchor: (paragraphStart: Int, paragraphLength: Int, offset: Int)?
        if let textView, let storage = textView.textStorage,
           textView.selectedRange().length == 0, storage.length > 0 {
            let selected = textView.selectedRange()
            let paragraph = paragraphRange(selected, in: storage)
            let clamped = min(max(selected.location, paragraph.location),
                              min(NSMaxRange(paragraph), storage.length))
            anchor = (paragraph.location, paragraph.length, clamped - paragraph.location)
        }
        mutate { storage, range in
            // Marker characters differ by 1–2 UTF-16 units; edit from the end so
            // earlier paragraph ranges stay valid after each replacement.
            for paragraph in paragraphRanges(range, in: storage).reversed() {
                NoteRichText.toggleTodo(in: storage, paragraphRange: paragraph)
            }
        }
        if let anchor, let textView, let storage = textView.textStorage, storage.length > 0 {
            let text = storage.string as NSString
            let start = min(max(anchor.paragraphStart, 0), text.length - 1)
            let updated = paragraphRange(NSRange(location: start, length: 0), in: storage)
            let delta = updated.length - anchor.paragraphLength
            let contentEnd = updated.length > 0 && text.character(at: NSMaxRange(updated) - 1) == 10
                ? NSMaxRange(updated) - 1 : NSMaxRange(updated)
            let location = min(max(updated.location + anchor.offset + delta, updated.location),
                               contentEnd)
            textView.setSelectedRange(NSRange(location: location, length: 0))
        }
    }

    private enum TableCommand {
        case rowAbove, rowBelow, columnLeft, columnRight, deleteRow, deleteColumn, deleteTable
    }

    private func currentTableCell() -> NoteRichText.TableCellDescriptor? {
        guard let textView, let storage = textView.textStorage, storage.length > 0 else { return nil }
        let selected = textView.selectedRange()
        let location = min(max(selected.location, 0), storage.length - 1)
        return NoteRichText.tableCell(at: location, in: storage)
    }

    @objc private func tableClicked() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let cell = currentTableCell() {
            menu.addItem(disabledItem("第 \(cell.row + 1) 行 · 第 \(cell.column + 1) 列"))
            menu.addItem(.separator())
            menu.addItem(actionItem("在上方插入一行", #selector(tableInsertRowAbove)))
            menu.addItem(actionItem("在下方插入一行", #selector(tableInsertRowBelow)))
            menu.addItem(.separator())
            menu.addItem(actionItem("在左侧插入一列", #selector(tableInsertColumnLeft)))
            menu.addItem(actionItem("在右侧插入一列", #selector(tableInsertColumnRight)))
            menu.addItem(.separator())
            menu.addItem(actionItem("删除当前行", #selector(tableDeleteRow)))
            menu.addItem(actionItem("删除当前列", #selector(tableDeleteColumn)))
            menu.addItem(.separator())
            menu.addItem(actionItem("删除表格", #selector(tableDeleteTable)))
        } else {
            menu.addItem(disabledItem("插入表格"))
            for size in [(2, 2), (3, 3), (4, 3), (5, 4)] {
                let item = NSMenuItem(title: "\(size.0) 列 × \(size.1) 行",
                                      action: #selector(insertTable(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = size
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil,
                   at: NSPoint(x: tableButton.frame.minX, y: bounds.maxY + 4), in: self)
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func tableInsertRowAbove() { editCurrentTable(.rowAbove) }
    @objc private func tableInsertRowBelow() { editCurrentTable(.rowBelow) }
    @objc private func tableInsertColumnLeft() { editCurrentTable(.columnLeft) }
    @objc private func tableInsertColumnRight() { editCurrentTable(.columnRight) }
    @objc private func tableDeleteRow() { editCurrentTable(.deleteRow) }
    @objc private func tableDeleteColumn() { editCurrentTable(.deleteColumn) }
    @objc private func tableDeleteTable() { editCurrentTable(.deleteTable) }

    private func editCurrentTable(_ command: TableCommand) {
        guard let textView, let storage = textView.textStorage, storage.length > 0,
              let cell = currentTableCell() else { return }
        guard textView.shouldChangeText(in: cell.range, replacementString: "") else { return }
        let table = cell.table
        let caret: NSRange?
        switch command {
        case .rowAbove:
            caret = NoteRichText.insertRow(in: storage, at: cell.row, table: table, template: cell)
        case .rowBelow:
            caret = NoteRichText.insertRow(in: storage, at: cell.row + 1, table: table, template: cell)
        case .columnLeft:
            caret = NoteRichText.insertColumn(in: storage, at: cell.column, table: table, template: cell)
        case .columnRight:
            caret = NoteRichText.insertColumn(in: storage, at: cell.column + 1, table: table, template: cell)
        case .deleteRow:
            caret = NoteRichText.deleteRow(in: storage, row: cell.row, table: table, template: cell)
        case .deleteColumn:
            caret = NoteRichText.deleteColumn(in: storage, column: cell.column, table: table, template: cell)
        case .deleteTable:
            caret = NoteRichText.removeTableStructure(in: storage, table: table)
        }
        guard let caret else { return }
        textView.setSelectedRange(caret)
        NoteRichText.fitTables(in: storage, maxWidth: displayWidth())
        textView.didChangeText()
        refreshState()
        onChanged?()
    }

    @objc private func insertTable(_ sender: NSMenuItem) {
        guard let size = sender.representedObject as? (Int, Int),
              let body = NoteRichText.table(rows: size.1, columns: size.0),
              let textView, let storage = textView.textStorage else { return }
        let start = textView.selectedRange().location
        insert(body)
        NoteRichText.fitTables(in: storage, maxWidth: displayWidth())
        // Put the caret in the first cell, ready to type — leaving it after the trailing
        // newline meant the user had to click the first cell before entering anything.
        let inserted = NSRange(location: start, length: body.length)
        if let first = NoteRichText.tableCellDescriptors(in: storage)
            .first(where: { NSLocationInRange($0.range.location, inserted) }) {
            textView.setSelectedRange(NoteRichText.tableCaret(in: first))
            refreshState()
        }
    }

    /// Public so the window controller's image picker can drop a picked file into the body
    /// through the same undo / save plumbing as a toolbar edit.
    func insertImage(data: Data, fileExtension: String) {
        guard let body = NoteRichText.imageBody(data: data,
                                                fileExtension: fileExtension,
                                                displayWidth: displayWidth()) else { return }
        insert(body)
    }

    /// Replacement-path insertion: `shouldChangeText` records the undo and honours a delegate
    /// veto, `didChangeText` repaints the layout and fires the change notification the
    /// controller's debounced save listens to.
    private func insert(_ content: NSAttributedString) {
        guard let textView, let storage = textView.textStorage else { return }
        let selected = textView.selectedRange()
        guard NSMaxRange(selected) <= storage.length else { return }
        guard textView.shouldChangeText(in: selected, replacementString: content.string) else { return }
        storage.replaceCharacters(in: selected, with: content)
        let tail = NSRange(location: NSMaxRange(selected) + content.length, length: 0)
        textView.setSelectedRange(tail)
        textView.didChangeText()
        refreshState()
        onChanged?()
    }

    @objc func linkClicked() {
        guard let textView, let storage = textView.textStorage, storage.length > 0 else { return }
        let selected = textView.selectedRange()
        guard NSMaxRange(selected) <= storage.length else { return }
        let probe = selected.length > 0
            ? selected.location
            : min(max(selected.location - 1, 0), storage.length - 1)
        var existingRange = NSRange(location: 0, length: 0)
        let existing = storage.attribute(.link, at: probe, effectiveRange: &existingRange)
        if existing != nil, selected.length == 0 {
            mutate { target, _ in
                // Remove only the linked run; the old paragraph-wide removal also wiped
                // links (and underlines) on neighbouring words.
                guard existingRange.length > 0, NSMaxRange(existingRange) <= target.length else { return }
                target.removeAttribute(.link, range: existingRange)
                target.removeAttribute(.underlineStyle, range: existingRange)
                target.addAttribute(.foregroundColor, value: NSColor.textColor, range: existingRange)
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = "添加链接"
        alert.informativeText = "选中文字会成为链接文字。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "https://"
        field.stringValue = (existing as? URL)?.absoluteString ?? (existing as? String) ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var url = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        if !url.contains("://"), !url.hasPrefix("mailto:") { url = "https://" + url }
        guard let link = URL(string: url) else { return }
        guard let target = selected.length > 0 ? selected : styleTarget(selected, in: storage) else {
            return
        }
        mutate { storage, _ in
            guard NSMaxRange(target) <= storage.length else { return }
            storage.addAttribute(.link, value: link, range: target)
            storage.addAttribute(.foregroundColor, value: Theme.accent, range: target)
        }
    }

    @objc private func imageClicked() { onPickImage?() }

    @objc func clearFormattingClicked() {
        mutate { storage, range in
            let target = range.length > 0 ? range : paragraphRange(range, in: storage)
            guard target.length > 0 else { return }
            NoteRichText.clearFormatting(in: storage, range: target)
        }
    }

    @objc private func pickColour() {
        colourTarget = .text
        presentPanel()
    }

    @objc private func pickHighlight() {
        colourTarget = .highlight
        presentPanel()
    }

    private func presentPanel() {
        guard let textView, textView.isEditable else {
            NSSound.beep()
            return
        }
        ownsColourPanel = true
        let panel = NSColorPanel.shared
        panel.isContinuous = true
        // The shared colour panel remembers its last frame, which can live on another
        // display (negative-y window coordinates) — that made the paintbrush look dead
        // because the panel opened off-screen. Re-anchor it under the clicked button
        // and clamp it into the note window's visible screen every time.
        position(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    private func position(_ panel: NSColorPanel) {
        guard let textView, let host = textView.window ?? window else { return }
        let anchor = colourTarget == .text ? colorButton : highlightButton
        let anchorRect = anchor.convert(anchor.bounds, to: nil)
        let screenRect = host.convertToScreen(anchorRect)
        let visible = (host.screen ?? NSScreen.main)?.visibleFrame ?? screenRect
        var size = panel.frame.size
        if size.width < 80 || size.height < 80 { size = NSSize(width: 250, height: 397) }
        var x = screenRect.midX - size.width / 2
        var y = screenRect.minY - size.height - 8
        if y < visible.minY + 8 { y = screenRect.maxY + 8 }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        y = min(max(y, visible.minY + 8), visible.maxY - size.height - 8)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        panel.level = host.level
    }

    /// Applies the panel's colour to the live selection. Continuous mode means this fires on
    /// every drag, so the undo registration happens per call — an undo step per drag frame is
    /// the same trade `NSColorPanel` makes in every Mac app. With only an insertion point,
    /// the colour becomes the typing attribute for the next characters (standard editor
    /// behaviour instead of a dead button that just beeps).
    private func applyColour(_ color: NSColor) {
        guard ownsColourPanel, let textView, let storage = textView.textStorage,
              textView.window?.isVisible == true else { return }
        let range = textView.selectedRange()
        if range.length == 0 {
            // An insertion-point brush still paints the word/character at the caret
            // (same target as bold/italic) so the click has visible feedback, and also
            // updates typing attributes for whatever is typed next.
            var attributes = textView.typingAttributes
            switch colourTarget {
            case .text: attributes[.foregroundColor] = color
            case .highlight: attributes[.backgroundColor] = color
            }
            textView.typingAttributes = attributes
            guard let target = styleTarget(range, in: storage) else { return }
            guard textView.shouldChangeText(in: target, replacementString: "") else { return }
            switch colourTarget {
            case .text:
                storage.addAttribute(.foregroundColor, value: color, range: target)
            case .highlight:
                storage.addAttribute(.backgroundColor, value: color, range: target)
            }
            textView.didChangeText()
            onChanged?()
            return
        }
        guard NSMaxRange(range) <= storage.length else { return }
        guard textView.shouldChangeText(in: range, replacementString: "") else { return }
        switch colourTarget {
        case .text:
            storage.addAttribute(.foregroundColor, value: color, range: range)
        case .highlight:
            storage.addAttribute(.backgroundColor, value: color, range: range)
        }
        textView.didChangeText()
        onChanged?()
    }

    /// The bar is a plain view, so its controller has to tear the panel observer down — a
    /// dangling observer retaining `self` would keep a closed notes window alive.
    func shutdown() {
        ownsColourPanel = false
        if let colourObserver {
            NotificationCenter.default.removeObserver(colourObserver)
            self.colourObserver = nil
        }
    }
}

private extension NSFont {
    /// A copy of this font with bold forced on or off. `withSymbolicTraits` alone cannot
    /// REMOVE a trait — passing an empty option set means "no change" — so the descriptor is
    /// rebuilt from its own traits minus the one being cleared.
    func strikingBold(_ on: Bool) -> NSFont {
        var traits = fontDescriptor.symbolicTraits
        if on { traits.insert(.bold) } else { traits.remove(.bold) }
        let descriptor = fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }

    func strikingItalic(_ on: Bool) -> NSFont {
        var traits = fontDescriptor.symbolicTraits
        if on { traits.insert(.italic) } else { traits.remove(.italic) }
        let descriptor = fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
