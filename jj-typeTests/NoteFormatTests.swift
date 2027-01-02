//
//  NoteFormatTests.swift
//  jj-typeTests
//
//  The notes panel is AppKit, so what a test can reach is the projection layer
//  the rows are built from: how a body folds into a preview + excerpt line, how
//  many tags a row is allowed to show, and the age label's boundaries. Those
//  strings are the whole information density of a row, and the relative-date
//  ramp (刚刚 → 分钟前 → 小时前 → 昨天 → 日期) is exactly the kind of thing a
//  careless edit shifts by one comparison.
//

import XCTest
@testable import jj_type

final class NoteFormatTests: XCTestCase {

    private let calendar = Calendar.current

    /// Fixed anchor: mid-afternoon, so both the 小时前 branch and the
    /// day-boundary branches are reachable without depending on when CI runs.
    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    private var noon: Date { date(2026, 12, 30, 15, 0) }

    // MARK: - Relative age

    func testRelativeDateRamp() {
        let now = noon
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-30), now: now), "刚刚")
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-59), now: now), "刚刚")
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-61), now: now), "1 分钟前")
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-20 * 60), now: now), "20 分钟前")
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-59 * 60 - 59), now: now), "59 分钟前")
        // 5 h before 15:00 is still the same day → the hour branch, not 昨天.
        XCTAssertEqual(NoteFormat.relativeDate(now.addingTimeInterval(-5 * 3600), now: now), "5 小时前")
    }

    func testRelativeDateCrossesMidnightIntoYesterday() {
        // 01:00 minus 3 h = 22:00 the day before: more than an hour AND not the
        // same day, so the hour branch must NOT win.
        let atOneAm = date(2026, 12, 30, 1, 0)
        XCTAssertEqual(NoteFormat.relativeDate(atOneAm.addingTimeInterval(-3 * 3600),
                                              now: atOneAm, calendar: calendar), "昨天 22:00")
        XCTAssertEqual(NoteFormat.relativeDate(noon.addingTimeInterval(-25 * 3600), now: noon), "昨天 14:00")
    }

    func testRelativeDateFallsBackToCalendarDaysAndYears() {
        XCTAssertEqual(NoteFormat.relativeDate(date(2026, 3, 7, 9, 5), now: noon), "3月7日")
        XCTAssertEqual(NoteFormat.relativeDate(date(2024, 3, 7, 9, 5), now: noon), "2024年3月7日")
    }

    func testFutureDateReadsAsJustNowInsteadOfANegativeCount() {
        // Clock skew / a note stamped on another machine must never render 「-3 分钟前」.
        XCTAssertEqual(NoteFormat.relativeDate(noon.addingTimeInterval(3600), now: noon), "刚刚")
    }

    func testFullDateIsSortableAndExact() {
        XCTAssertEqual(NoteFormat.fullDate(noon, calendar: calendar), "2026-12-30 15:00")
    }

    func testCharacterCountSwitchesToThousands() {
        XCTAssertEqual(NoteFormat.characterCount(0), "0 字")
        XCTAssertEqual(NoteFormat.characterCount(812), "812 字")
        XCTAssertEqual(NoteFormat.characterCount(9_999), "9999 字")
        XCTAssertEqual(NoteFormat.characterCount(10_000), "10.0k 字")
        XCTAssertEqual(NoteFormat.characterCount(14_300), "14.3k 字")
    }

    // MARK: - Row projections

    func testPreviewFoldsTheFirstLineOnly() {
        let note = Note(text: "\n\t  第一行\t带制表符\n第二行")
        XCTAssertEqual(note.previewText, "第一行 带制表符")
    }

    func testPreviewTruncatesALongParagraph() {
        let note = Note(text: String(repeating: "字", count: 200))
        XCTAssertTrue(note.previewText.hasSuffix("…"))
        XCTAssertEqual(note.previewText.count, 161)
    }

    func testExcerptIsTheBodyAfterItsFirstLineFoldedOntoOneLine() {
        let note = Note(text: "标题\n\n  第二段  \n第三段")
        XCTAssertEqual(note.excerptText, "第二段 · 第三段")
        XCTAssertTrue(note.hasExcerpt)
    }

    func testSingleLineNoteHasNoExcerptLineAtAll() {
        let note = Note(text: "只有一行")
        XCTAssertEqual(note.excerptText, "")
        XCTAssertFalse(note.hasExcerpt)
    }

    func testExcerptTruncatesIndependentlyOfThePreview() {
        let note = Note(text: "标题\n" + String(repeating: "a", count: 200))
        XCTAssertTrue(note.excerptText.hasSuffix("…"))
        XCTAssertEqual(note.excerptText.count, 121)
    }

    // MARK: - Tags

    func testTagSummaryCapsWhatARowShows() {
        let note = Note(text: "#a #b #c #d #e")
        XCTAssertEqual(note.tags, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(note.tagSummary(limit: 3), "#a #b #c +2")
        XCTAssertEqual(note.tagSummary(limit: 5), "#a #b #c #d #e")
        XCTAssertEqual(Note(text: "无标签").tagSummary(), "")
    }

    func testTagParserIgnoresBareHashesAndDeduplicates() {
        XCTAssertEqual(Note.tags(in: "issue #1234 需要跟进"), ["1234"])
        XCTAssertEqual(Note.tags(in: "#! 和 # 都不是标签"), [])
        XCTAssertEqual(Note.tags(in: "#微信 #wechat #微信 #Todo2"), ["微信", "wechat", "todo2"])
        XCTAssertEqual(Note(text: "x", tags: ["given"]).tags, ["given"])
    }
}
