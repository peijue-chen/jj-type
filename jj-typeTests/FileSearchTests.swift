//
//  FileSearchTests.swift
//  jj-typeTests
//
//  The launcher's filename search shells out to `mdfind`, so the only
//  deterministic part is the pure layer around it: query gating, the predicate
//  handed to Spotlight, noise filtering, and the ranking that decides whether
//  typing `AGENTS` surfaces `AGENTS.md` or some deep folder. Those rules encode
//  measured decisions (no directory bonus, extension-stem just below an exact
//  name, a hard score floor of 1) that are easy to undo by accident.
//

import XCTest
@testable import jj_type

final class FileSearchTests: XCTestCase {

    // MARK: - Query gating

    func testShouldSearchIgnoresTooShortAndPathLikeQueries() {
        XCTAssertFalse(FileSearch.shouldSearch("a"))
        XCTAssertFalse(FileSearch.shouldSearch("   "))
        XCTAssertFalse(FileSearch.shouldSearch("/usr/local/bin"), "absolute paths belong to the direct row")
        XCTAssertFalse(FileSearch.shouldSearch("~/notes"))
        XCTAssertFalse(FileSearch.shouldSearch(".hidden"))
        XCTAssertFalse(FileSearch.shouldSearch(":8080"), "port queries belong to the port row")
        XCTAssertFalse(FileSearch.shouldSearch("https://example.com"))
        XCTAssertTrue(FileSearch.shouldSearch("report"))
        XCTAssertTrue(FileSearch.shouldSearch(" 报 告 "))
    }

    // MARK: - Predicate construction

    func testEscapeProtectsOnlyStructuralCharacters() {
        XCTAssertEqual(FileSearch.escapePredicateValue(#"a"b"#), #"a\"b"#)
        XCTAssertEqual(FileSearch.escapePredicateValue("back\\slash"), #"back\\slash"#)
        // `*` and `?` stay live as wildcards — deliberate, not an escape bug.
        XCTAssertEqual(FileSearch.escapePredicateValue("wi?d*x"), "wi?d*x")
    }

    func testEscapeDropsControlCharacters() {
        XCTAssertEqual(FileSearch.escapePredicateValue("line1\nline2\ttab"), "line1 line2 tab")
        XCTAssertEqual(FileSearch.escapePredicateValue("bell\u{7}"), "bell")
        XCTAssertEqual(FileSearch.escapePredicateValue("cr\r"), "cr ")
    }

    func testPredicateIsCaseInsensitiveSubstringOnName() {
        XCTAssertEqual(FileSearch.predicate(for: "report"), #"kMDItemFSName == "*report*"cd"#)
        // A quote inside the query must not terminate the literal.
        XCTAssertEqual(FileSearch.predicate(for: #"x"y"#), #"kMDItemFSName == "*x\"y*"cd"#)
    }

    // MARK: - Noise filtering

    func testAlwaysNoiseIsFilteredEvenWithoutTheDevExclusion() {
        for path in ["/Users/me/.Trash/a.pdf",
                     "/Users/me/Library/Caches/x.png",
                     "/repo/build/out.bin",
                     "/repo/build-debug/app/JJType.app",
                     "/repo/.git/config",
                     "/repo/iOS/Pods/Lib/Lib.h",
                     "/Users/me/Library/Developer/CoreSimulator/Devices/x"] {
            XCTAssertTrue(FileSearch.isNoise(path: path, excludeDev: false), path)
        }
    }

    func testDevelopmentTreesAreOnlyFilteredWhenAsked() {
        for path in ["/Users/me/proj/node_modules/left-pad/index.js",
                     "/Users/me/proj/dist/bundle.js",
                     "/Users/me/proj/.venv/lib/x.py",
                     "/Users/me/proj/__pycache__/main.cpython-312.pyc"] {
            XCTAssertTrue(FileSearch.isNoise(path: path, excludeDev: true), path)
            XCTAssertFalse(FileSearch.isNoise(path: path, excludeDev: false), path)
        }
        XCTAssertFalse(FileSearch.isNoise(path: "/Users/me/Documents/report.pdf", excludeDev: true))
    }

    // MARK: - Ranking

    /// One fixed shallow path so only the NAME shape moves the score; the depth
    /// bonus for this path is +10 and there is no recency bonus.
    private func scored(_ query: String, _ name: String,
                        path: String = "/Users/me/Documents/x",
                        modified: Date? = nil) -> Int {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // `-1` can never be a real score (the implementation floors at 1), so a
        // wrong expectation reads as "did not match" instead of a silent 0.
        return FileSearch.score(query: query, name: name, path: path,
                                modified: modified, now: now) ?? -1
    }

    func testExactNameBeatsExtensionStemBeatsPrefix() {
        XCTAssertEqual(scored("agents", "agents"), 110)
        XCTAssertEqual(scored("agents", "AGENTS.md"), 106, "stem match sits just below an exact name")
        XCTAssertEqual(scored("agents", "agents-notes.txt"), 90)
    }

    func testWordBoundaryBeatsInnerSubstring() {
        XCTAssertEqual(scored("report", "monthly-report.pdf"), 70)
        XCTAssertEqual(scored("report", "wingreport.pdf"), 50)
        XCTAssertEqual(scored("report", "report.pdf"), 106, "extension-stem beats boundary")
    }

    func testMatchingIgnoresCaseDiacriticsAndWidth() {
        XCTAssertEqual(scored("REPORT", "report.pdf"), 106)
        XCTAssertEqual(scored("report", "réport.md"), scored("report", "report.md"),
                       "diacritic folding must not lose the match")
        XCTAssertEqual(scored("report", "ＲＥPORT.md"), scored("report", "report.md"),
                       "width folding must not lose the match")
        XCTAssertEqual(scored("report", "the-réport.txt"), 70)
    }

    func testPathOnlyMatchRanksBelowEveryNameMatch() {
        let deep = scored("budget", "q4.xlsx", path: "/Users/me/Documents/budget/q4.xlsx")
        XCTAssertEqual(deep, 28, "18 base + 10 shallow-path bonus")
        XCTAssertLessThan(deep, scored("budget", "budget.pdf"))
    }

    func testUnrelatedNameAndEmptyQueryScoreNil() {
        XCTAssertNil(FileSearch.score(query: "invoice", name: "report.pdf",
                                      path: "/Users/me/Documents/x", modified: nil, now: Date()))
        XCTAssertNil(FileSearch.score(query: "   ", name: "report.pdf",
                                      path: "/Users/me/Documents/x", modified: nil, now: Date()))
        XCTAssertNil(FileSearch.score(query: "report", name: "",
                                      path: "/Users/me/Documents/x", modified: nil, now: Date()))
    }

    func testBuildArtifactExtensionsAreBuried() {
        XCTAssertEqual(scored("app", "app.pdf"), 106)
        XCTAssertEqual(scored("app", "app.log"), 76, "a junk extension costs 30")
        XCTAssertEqual(scored("main", "main.pyc"), 76)
        XCTAssertLessThan(scored("app", "app.dSYM"), scored("app", "app.pdf"))
    }

    func testRecencyNeverOverturnsANameShapeAdvantage() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let base = FileSearch.score(query: "report", name: "report.pdf",
                                    path: "/Users/me/Documents/x", modified: nil, now: now) ?? -1
        let fresh = FileSearch.score(query: "report", name: "report.pdf",
                                     path: "/Users/me/Documents/x",
                                     modified: now.addingTimeInterval(-86_400), now: now) ?? -1
        let month = FileSearch.score(query: "report", name: "report.pdf",
                                     path: "/Users/me/Documents/x",
                                     modified: now.addingTimeInterval(-86_400 * 30), now: now) ?? -1
        let ancient = FileSearch.score(query: "report", name: "report.pdf",
                                       path: "/Users/me/Documents/x",
                                       modified: now.addingTimeInterval(-86_400 * 400), now: now) ?? -1
        XCTAssertEqual(fresh, base + 8)
        XCTAssertEqual(month, base + 4)
        XCTAssertEqual(ancient, base, "a year-old file keeps the plain score")
        XCTAssertGreaterThan(fresh, 50 + 10 + 8, "prefix still beats a fresh word-boundary hit")
    }

    func testDepthDecaysAndScoreHasAFloor() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let mid = FileSearch.score(query: "report", name: "report.pdf",
                                   path: "/a/b/c/d/e/f/report.pdf", modified: nil, now: now) ?? -1
        XCTAssertEqual(mid, 101, "7-8 path components get a reduced bonus")
        let buried = String(repeating: "x/", count: 20) + "wingreport.log"
        XCTAssertEqual(FileSearch.score(query: "report", name: "wingreport.log",
                                       path: buried, modified: nil, now: now),
                       1, "40 - 30 junk - 10 deep would be 0; the floor keeps it visible but last")
    }

    func testRankingOrdersARealisticCandidateSet() {
        let names = ["agents.md", "AGENTS", "the-agents-note.txt", "reagents.pdf"]
        let ranked = names
            .map { ($0, scored("agents", $0)) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        XCTAssertEqual(ranked, ["AGENTS", "agents.md", "the-agents-note.txt", "reagents.pdf"])
    }
}
