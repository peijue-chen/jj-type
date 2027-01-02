//
//  SettingsSearchTests.swift
//  jj-typeTests
//
//  Hosted logic tests (`@testable import jj_type`): the settings search core is
//  pure, so these run without any window and pin the ranking rules that made the
//  feature usable — pinyin/initials matching and the section-header-over-hint
//  ordering.
//

import XCTest
@testable import jj_type

final class SettingsSearchTests: XCTestCase {

    private var index: SettingsSearchIndex {
        SettingsSearchIndex([
            SettingsSearchEntry(pageIndex: 0, title: "通用", subtitle: "开机自启、日志与系统集成",
                                fields: [
                                    SettingsSearchField(kind: .checkboxTitle, text: "在菜单栏显示系统监控"),
                                    SettingsSearchField(kind: .hint, text: "开启后每小时自动检查一次更新"),
                                ]),
            SettingsSearchEntry(pageIndex: 1, title: "网络守护", subtitle: "断网自动切换备用网络",
                                fields: [
                                    SettingsSearchField(kind: .sectionHeader, text: "备用网络"),
                                    SettingsSearchField(kind: .formLabel, text: "中断判定阈值"),
                                ]),
        ])
    }

    func testPageTitleMatchesTopResult() {
        let hits = index.search("网络守护")
        XCTAssertEqual(hits.first?.pageIndex, 1)
        XCTAssertTrue(hits.first?.isPageHit ?? false)
    }

    func testInitialsMatchChineseText() {
        // "wlsh" = 网络守护
        XCTAssertTrue(index.search("wlsh").contains { $0.pageIndex == 1 })
    }

    func testLatinSubstringMatchesFormLabel() {
        let hits = index.search("阈值")
        XCTAssertEqual(hits.first?.pageIndex, 1)
        XCTAssertEqual(hits.first?.matchedKind, .formLabel)
    }

    func testHeaderOutranksHintForTheSameWords() {
        let shared = SettingsSearchIndex([
            SettingsSearchEntry(pageIndex: 0, title: "A", fields: [
                SettingsSearchField(kind: .hint, text: "备用网络 的说明文字"),
            ]),
            SettingsSearchEntry(pageIndex: 1, title: "B", fields: [
                SettingsSearchField(kind: .sectionHeader, text: "备用网络"),
            ]),
        ])
        XCTAssertEqual(shared.search("备用网络").first?.pageIndex, 1)
    }

    func testEmptyQueryReturnsNothing() {
        XCTAssertTrue(index.search("   ").isEmpty)
    }

    func testUnknownQueryReturnsNothing() {
        XCTAssertTrue(index.search("zzzqqq不存在").isEmpty)
    }

    func testPreviewCollapsesNewlinesAndClips() {
        XCTAssertEqual(SettingsSearchResult.preview("a\nb\tc"), "a b c")
        let long = String(repeating: "字", count: 120)
        let preview = SettingsSearchResult.preview(long, limit: 10)
        XCTAssertEqual(preview.count, 11)
        XCTAssertTrue(preview.hasSuffix("…"))
    }
}
