//
//  NoteEditingTests.swift
//  jj-typeTests
//
//  Pure editing contracts for the notes toolbar and table structure: markdown round
//  trips, row/column geometry, and clear-formatting attributes. No AppKit window or
//  real note store is involved, so these run in CI without touching user data.
//

import AppKit
import XCTest
@testable import jj_type

final class NoteEditingTests: XCTestCase {

    private func descriptors(_ storage: NSAttributedString) -> [NoteRichText.TableCellDescriptor] {
        NoteRichText.tableCellDescriptors(in: storage)
    }

    private func dimensions(_ storage: NSAttributedString) -> (rows: Int, columns: Int) {
        let cells = descriptors(storage)
        return (Set(cells.map(\.row)).count, Set(cells.map(\.column)).count)
    }

    func testEmptyTableMarkdownRoundTripKeepsGeometry() {
        guard let table = NoteRichText.table(rows: 2, columns: 3) else {
            return XCTFail("table builder failed")
        }
        XCTAssertEqual(NoteRichText.plainProjection(of: table), "表格")
        let markdown = NoteDocument.markdown(of: table, saveImage: nil)
        guard let round = NoteRichText.attributed(markdown: markdown, resolveImage: { _ in nil }) else {
            return XCTFail("markdown reader failed")
        }
        let size = dimensions(round)
        XCTAssertEqual(size.rows, 2, "blank rows must not be mistaken for separator syntax")
        XCTAssertEqual(size.columns, 3)
        XCTAssertEqual(descriptors(round).count, 6)
    }

    func testTableMarkdownEscapesPipeAndKeepsInlineFormatting() {
        guard let table = NoteRichText.table(rows: 2, columns: 2)?.mutableCopy()
                as? NSMutableAttributedString else {
            return XCTFail("table builder failed")
        }
        let first = descriptors(table)[0]
        table.replaceCharacters(in: NSRange(location: first.range.location, length: 1), with: "a|b")
        let markdown = NoteDocument.markdown(of: table, saveImage: nil)
        XCTAssertTrue(markdown.contains("a\\|b"))
        guard let round = NoteRichText.attributed(markdown: markdown, resolveImage: { _ in nil }) else {
            return XCTFail("markdown reader failed")
        }
        XCTAssertTrue(round.string.contains("a|b"))
    }

    func testTableRowAndColumnEditingKeepsCoordinatesConsistent() {
        guard let table = NoteRichText.table(rows: 2, columns: 2)?.mutableCopy()
                as? NSMutableAttributedString else {
            return XCTFail("table builder failed")
        }
        var cells = descriptors(table)
        let tableRef = cells[0].table
        // Insert a row between row 0 and row 1, then append a fourth row.
        XCTAssertNotNil(NoteRichText.insertRow(in: table, at: 1, table: tableRef, template: cells[0]))
        cells = descriptors(table)
        XCTAssertEqual(dimensions(table).rows, 3)
        XCTAssertNotNil(NoteRichText.insertRow(in: table, at: 3, table: tableRef, template: cells.last!))
        XCTAssertEqual(dimensions(table).rows, 4)
        XCTAssertEqual(descriptors(table).count, 8)

        // Insert a column right of column 0; all rows gain one cell.
        cells = descriptors(table)
        XCTAssertNotNil(NoteRichText.insertColumn(in: table, at: 1, table: tableRef, template: cells[0]))
        XCTAssertEqual(dimensions(table).columns, 3)
        XCTAssertEqual(descriptors(table).count, 12)

        // Delete row 2 and column 1; coordinates are reindexed, not left with gaps.
        cells = descriptors(table)
        let rowVictim = cells.first(where: { $0.row == 2 && $0.column == 0 })!
        XCTAssertNotNil(NoteRichText.deleteRow(in: table, row: 2, table: tableRef, template: rowVictim))
        XCTAssertEqual(dimensions(table).rows, 3)
        cells = descriptors(table)
        let columnVictim = cells.first(where: { $0.column == 1 })!
        XCTAssertNotNil(NoteRichText.deleteColumn(in: table, column: 1, table: tableRef, template: columnVictim))
        XCTAssertEqual(dimensions(table).columns, 2)
        XCTAssertEqual(descriptors(table).count, 6)

        let markdown = NoteDocument.markdown(of: table, saveImage: nil)
        guard let round = NoteRichText.attributed(markdown: markdown, resolveImage: { _ in nil }) else {
            return XCTFail("markdown reader failed")
        }
        XCTAssertEqual(dimensions(round).rows, 3)
        XCTAssertEqual(dimensions(round).columns, 2)
    }

    func testMarkdownRoundTripsTextColorAndHighlight() {
        let source = NSMutableAttributedString(string: "红色文字 高亮", attributes: [
            .font: NoteTypography.bodyFont(),
            .foregroundColor: NSColor.textColor,
        ])
        source.addAttribute(.foregroundColor,
                            value: NSColor(srgbRed: 1, green: 0.2, blue: 0.1, alpha: 1),
                            range: NSRange(location: 0, length: 4))
        source.addAttribute(.backgroundColor,
                            value: NSColor(srgbRed: 1, green: 0.95, blue: 0.4, alpha: 1),
                            range: NSRange(location: 5, length: 2))
        let markdown = NoteDocument.markdown(of: source, saveImage: nil)
        XCTAssertTrue(markdown.contains("color: #FF331A"))
        XCTAssertTrue(markdown.contains("background-color: #FFF266"))
        guard let round = NoteRichText.attributed(markdown: markdown, resolveImage: { _ in nil }) else {
            return XCTFail("markdown reader failed")
        }
        var foreground: NSColor?
        var background: NSColor?
        round.enumerateAttributes(in: NSRange(location: 0, length: round.length)) { attrs, range, _ in
            let text = (round.string as NSString).substring(with: range)
            if text.contains("红色") { foreground = attrs[.foregroundColor] as? NSColor }
            if text.contains("高亮") { background = attrs[.backgroundColor] as? NSColor }
        }
        XCTAssertEqual(foreground?.hexRGBString, "#FF331A")
        XCTAssertEqual(background?.hexRGBString, "#FFF266")
    }

    func testClearFormattingRestoresTextColorAndPreservesTableCellBlocks() {
        let mixed = NSMutableAttributedString(
            string: "Title\nbody\n",
            attributes: [
                .font: NoteTypography.headingFont(level: 1),
                .foregroundColor: NSColor.systemRed,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ])
        guard let table = NoteRichText.table(rows: 1, columns: 2) else {
            return XCTFail("table builder failed")
        }
        mixed.append(table)
        NoteRichText.clearFormatting(in: mixed, range: NSRange(location: 0, length: mixed.length))

        let font = mixed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.pointSize, NoteTypography.bodySize)
        let color = mixed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color?.isEffectivelyTextColor, true)
        XCTAssertNil(mixed.attribute(.underlineStyle, at: 0, effectiveRange: nil))

        let cells = descriptors(mixed)
        XCTAssertEqual(cells.count, 2)
        for cell in cells {
            let style = mixed.attribute(.paragraphStyle, at: cell.range.location,
                                        effectiveRange: nil) as? NSParagraphStyle
            XCTAssertTrue(style?.textBlocks.contains(where: { $0 is NSTextTableBlock }) == true,
                          "clearing formatting must not strip a table cell's block")
        }
    }
}
