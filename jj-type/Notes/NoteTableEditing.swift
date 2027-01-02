//
//  NoteTableEditing.swift
//  jj-type
//
//  Structural editing for NSTextTableBlock-backed note tables.
//
//  The HTML reader represents every cell as one paragraph whose paragraph style owns
//  one NSTextTableBlock. Row/column coordinates live on the BLOCK, not on the table,
//  so insertion and deletion must replace those blocks with corrected coordinates.
//  Text edits are performed back-to-front wherever ranges move. Keeping the same
//  NSTextTable instance is intentional: NoteDocument groups cells by table identity.
//

import AppKit

extension NoteRichText {
    struct TableCellDescriptor {
        let range: NSRange
        let block: NSTextTableBlock

        var table: NSTextTable { block.table }
        var row: Int { block.startingRow }
        var column: Int { block.startingColumn }
    }

    /// Every table cell paragraph in document order.
    static func tableCellDescriptors(in attributed: NSAttributedString) -> [TableCellDescriptor] {
        guard attributed.length > 0 else { return [] }
        var cells: [TableCellDescriptor] = []
        attributed.enumerateAttribute(.paragraphStyle,
                                      in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle else { return }
            guard let block = style.textBlocks.compactMap({ $0 as? NSTextTableBlock }).first else { return }
            cells.append(TableCellDescriptor(range: range, block: block))
        }
        return cells
    }

    /// The cell containing a caret. A position at the end of a cell's trailing newline
    /// still belongs to that cell; a position at the next cell's first character belongs
    /// to the next cell (important for Backspace at a cell boundary).
    static func tableCell(at location: Int,
                          in storage: NSMutableAttributedString) -> TableCellDescriptor? {
        let cells = tableCellDescriptors(in: storage)
        if let containing = cells.first(where: { NSLocationInRange(location, $0.range) }) {
            return containing
        }
        return cells.last(where: { location == NSMaxRange($0.range) })
    }

    /// Caret at the content end of a cell, before its trailing paragraph separator.
    static func tableCaret(in cell: TableCellDescriptor) -> NSRange {
        NSRange(location: max(cell.range.location, NSMaxRange(cell.range) - 1), length: 0)
    }

    /// Inserts a row at `row`, shifting existing row coordinates down. Returns the
    /// caret in the first cell of the new row, or nil if the table no longer exists.
    @discardableResult
    static func insertRow(in storage: NSMutableAttributedString,
                          at row: Int,
                          table: NSTextTable,
                          template: TableCellDescriptor) -> NSRange? {
        let cells = tableCellDescriptors(in: storage).filter { $0.table === table }
        guard let last = cells.last else { return nil }
        let maximumRow = cells.map(\.row).max() ?? 0
        guard row >= 0, row <= maximumRow + 1 else { return nil }
        let columns = max(1, table.numberOfColumns)

        // Existing coordinates move, but text ranges do not. Do this before insertion.
        for cell in cells where cell.row >= row {
            replaceTableBlock(in: storage, cell: cell, row: cell.row + 1, column: cell.column)
        }

        let insertion: Int
        if row <= maximumRow, let following = cells.first(where: { $0.row == row }) {
            insertion = following.range.location
        } else {
            insertion = NSMaxRange(last.range)
        }

        let content = NSMutableAttributedString()
        for column in 0..<columns {
            content.append(newCell(in: storage, table: table, row: row, column: column,
                                   template: template))
        }
        storage.insert(content, at: insertion)
        return NSRange(location: insertion + 1, length: 0)
    }

    /// Inserts a column at `column`, shifting existing column coordinates right.
    @discardableResult
    static func insertColumn(in storage: NSMutableAttributedString,
                             at column: Int,
                             table: NSTextTable,
                             template: TableCellDescriptor) -> NSRange? {
        let cells = tableCellDescriptors(in: storage).filter { $0.table === table }
        guard !cells.isEmpty else { return nil }
        let oldColumns = max(1, table.numberOfColumns)
        guard column >= 0, column <= oldColumns else { return nil }
        table.numberOfColumns = oldColumns + 1

        for cell in cells where cell.column >= column {
            replaceTableBlock(in: storage, cell: cell, row: cell.row, column: cell.column + 1)
        }

        let rows = Array(Set(cells.map(\.row))).sorted()
        var insertions: [(row: Int, location: Int)] = []
        for row in rows {
            if let following = cells.first(where: { $0.row == row && $0.column == column }) {
                insertions.append((row, following.range.location))
            } else if let last = cells.last(where: { $0.row == row }) {
                insertions.append((row, NSMaxRange(last.range)))
            }
        }
        // Back-to-front so every stored location still addresses the original text.
        for insertion in insertions.sorted(by: { $0.location > $1.location }) {
            let content = newCell(in: storage, table: table, row: insertion.row,
                                  column: column, template: template)
            storage.insert(content, at: insertion.location)
        }
        // Re-locate the inserted cell after ALL row insertions: inserting rows above
        // the template row shifted its location, so the old pre-insertion offset
        // landed the caret in the previous cell.
        let updated = tableCellDescriptors(in: storage).filter { $0.table === table }
        if let inserted = updated.first(where: { $0.row == template.row && $0.column == column }) {
            return tableCaret(in: inserted)
        }
        return updated.last.map { tableCaret(in: $0) }
    }

    /// Deletes one row and returns a nearby caret. Removing the last remaining row
    /// intentionally removes only the table STRUCTURE, never its cell text.
    @discardableResult
    static func deleteRow(in storage: NSMutableAttributedString,
                          row: Int,
                          table: NSTextTable,
                          template: TableCellDescriptor) -> NSRange? {
        let cells = tableCellDescriptors(in: storage).filter { $0.table === table }
        guard !cells.isEmpty else { return nil }
        guard Set(cells.map(\.row)).count > 1 else {
            return removeTableStructure(in: storage, table: table)
        }
        for cell in cells.filter({ $0.row == row }).sorted(by: { $0.range.location > $1.range.location }) {
            storage.deleteCharacters(in: cell.range)
        }
        let remaining = tableCellDescriptors(in: storage).filter { $0.table === table }
        for cell in remaining where cell.row > row {
            replaceTableBlock(in: storage, cell: cell, row: cell.row - 1, column: cell.column)
        }
        let updated = tableCellDescriptors(in: storage).filter { $0.table === table }
        let targetRow = min(row, updated.map(\.row).max() ?? 0)
        let targetColumn = min(template.column, max(0, table.numberOfColumns - 1))
        if let target = updated.first(where: { $0.row == targetRow && $0.column == targetColumn })
            ?? updated.first(where: { $0.row == targetRow }) {
            return tableCaret(in: target)
        }
        return updated.last.map { tableCaret(in: $0) }
    }

    /// Deletes one column and returns a nearby caret.
    @discardableResult
    static func deleteColumn(in storage: NSMutableAttributedString,
                             column: Int,
                             table: NSTextTable,
                             template: TableCellDescriptor) -> NSRange? {
        let cells = tableCellDescriptors(in: storage).filter { $0.table === table }
        guard !cells.isEmpty else { return nil }
        let oldColumns = max(1, table.numberOfColumns)
        guard oldColumns > 1 else {
            return removeTableStructure(in: storage, table: table)
        }
        for cell in cells.filter({ $0.column == column }).sorted(by: { $0.range.location > $1.range.location }) {
            storage.deleteCharacters(in: cell.range)
        }
        table.numberOfColumns = oldColumns - 1
        let remaining = tableCellDescriptors(in: storage).filter { $0.table === table }
        for cell in remaining where cell.column > column {
            replaceTableBlock(in: storage, cell: cell, row: cell.row, column: cell.column - 1)
        }
        let updated = tableCellDescriptors(in: storage).filter { $0.table === table }
        let targetColumn = min(column, table.numberOfColumns - 1)
        if let target = updated.first(where: { $0.row == template.row && $0.column == targetColumn })
            ?? updated.first(where: { $0.row == template.row }) {
            return tableCaret(in: target)
        }
        return updated.last.map { tableCaret(in: $0) }
    }

    /// Removes only the current table's paragraph structure; text remains editable as
    /// ordinary paragraphs. The old implementation stripped every table in the note.
    @discardableResult
    static func removeTableStructure(in storage: NSMutableAttributedString,
                                     table: NSTextTable) -> NSRange? {
        let cells = tableCellDescriptors(in: storage).filter { $0.table === table }
        guard let first = cells.first else { return nil }
        for cell in cells {
            let style = storage.paragraphStyleCopy(at: cell.range.location)
            style.textBlocks = []
            storage.addAttribute(.paragraphStyle, value: style, range: cell.range)
        }
        return NSRange(location: first.range.location, length: 0)
    }

    /// Makes every table span the available body width with equal columns. The HTML
    /// reader sizes a table to its viewport (~754 pt), which rendered a brand-new table
    /// as a narrow strip where 「A1」 wrapped vertically on a small window. Called on
    /// insertion, column changes, body load and window resize.
    static func fitTables(in storage: NSMutableAttributedString, maxWidth: CGFloat) {
        guard maxWidth > 60, storage.length > 0 else { return }
        let cells = tableCellDescriptors(in: storage)
        guard !cells.isEmpty else { return }
        var groups: [ObjectIdentifier: [TableCellDescriptor]] = [:]
        for cell in cells {
            groups[ObjectIdentifier(cell.table), default: []].append(cell)
        }
        for group in groups.values {
            guard let table = group.first?.table else { continue }
            let columns = max(1, table.numberOfColumns, (group.map(\.column).max() ?? 0) + 1)
            let cellWidth = max(60, floor(maxWidth / CGFloat(columns)))
            for cell in group {
                let block = cell.block
                if abs(block.value(for: .width) - cellWidth) < 0.5,
                   block.valueType(for: .width) == .absoluteValueType {
                    continue
                }
                block.setValue(cellWidth, type: .absoluteValueType, for: .width)
                let style = storage.paragraphStyleCopy(at: cell.range.location)
                style.textBlocks = [block]
                storage.addAttribute(.paragraphStyle, value: style, range: cell.range)
            }
        }
    }

    private static func newCell(in storage: NSMutableAttributedString,
                                table: NSTextTable,
                                row: Int,
                                column: Int,
                                template: TableCellDescriptor) -> NSAttributedString {
        let block = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1,
                                     startingColumn: column, columnSpan: 1)
        let style = storage.paragraphStyleCopy(at: min(template.range.location, storage.length - 1))
        style.textBlocks = [block]
        let attributes = storage.attributes(at: min(template.range.location, storage.length - 1),
                                            effectiveRange: nil)
        return NSAttributedString(string: "\u{00A0}\n", attributes: [
            .font: attributes[.font] as? NSFont ?? NoteTypography.bodyFont(),
            .foregroundColor: attributes[.foregroundColor] as? NSColor ?? NSColor.textColor,
            .paragraphStyle: style,
        ])
    }

    private static func replaceTableBlock(in storage: NSMutableAttributedString,
                                          cell: TableCellDescriptor,
                                          row: Int,
                                          column: Int) {
        guard cell.range.location < storage.length else { return }
        let replacement = NSTextTableBlock(table: cell.table,
                                           startingRow: row, rowSpan: cell.block.rowSpan,
                                           startingColumn: column, columnSpan: cell.block.columnSpan)
        let style = storage.paragraphStyleCopy(at: cell.range.location)
        style.textBlocks = [replacement]
        storage.addAttribute(.paragraphStyle, value: style, range: cell.range)
    }
}
