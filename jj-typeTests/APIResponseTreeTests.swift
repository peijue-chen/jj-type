//
//  APIResponseTreeTests.swift
//  jj-typeTests
//
//  Two independent behaviours live in the response model, and both were broken in
//  ways the window cannot reveal: the indented text used to be produced by
//  serializing the WHOLE document and cutting it afterwards (a 20 MB body paid for a
//  40 MB string to show 500 KB), and the tree vanished silently above a byte cap.
//  These pin the budget writer character-for-character and the size gate plus the
//  wording that explains it, so a future "simplification" back to
//  `JSONSerialization.data(.prettyPrinted)` fails here instead of in the window.
//

import XCTest
@testable import jj_type

final class APIResponseTreeTests: XCTestCase {

    private func value(_ json: String) -> APIJSONValue {
        APIJSONValue.from(jsonObject: try! JSONSerialization.jsonObject(
            with: Data(json.utf8), options: [.fragmentsAllowed]))
    }

    private func presentation(_ body: String) -> APIResponsePresentation {
        APIResponsePresentation.make(from: APIResponse(statusCode: 200, statusText: "OK", headers: [],
                                                      body: Data(body.utf8), duration: 0.1,
                                                      finalURL: nil, mimeType: "application/json"))
    }

    /// `{"id":N,"name":"row-N"}` rows — the shape a real list endpoint returns.
    private func rows(_ count: Int) -> String {
        "[" + (1...count).map { "{\"id\":\($0),\"name\":\"row-\($0)\"}" }.joined(separator: ",") + "]"
    }

    // MARK: - Budgeted pretty writer

    func testPrettyShapeMatchesIndentedJson() {
        let (text, truncated) = value(#"{"a":1,"b":[true,null,"x"],"c":{}}"#)
            .prettyText(budget: 10_000)
        XCTAssertFalse(truncated)
        XCTAssertEqual(text, "{\n  \"a\" : 1,\n  \"b\" : [\n    true,\n    null,\n    \"x\"\n  ],\n  \"c\" : {}\n}")
    }

    func testPrettyEscapesAndKeepsNonAsciiLiteral() {
        let (text, _) = value(#"{"k":"a\nb\"c\\d\te 中文 /path"}"#).prettyText(budget: 10_000)
        XCTAssertTrue(text.contains("\\nb"), text)
        XCTAssertTrue(text.contains("\\\"c"), text)
        XCTAssertTrue(text.contains("\\\\d"), text)
        XCTAssertTrue(text.contains("\\te"), text)
        XCTAssertTrue(text.contains("中文 /path"), "no \\uXXXX churn and no slash escaping")
    }

    func testNumberLiteralsSurviveTheWriter() {
        let (text, _) = value(#"{"big":123456789012345678901234567890,"e":1.5e+300}"#)
            .prettyText(budget: 10_000)
        XCTAssertTrue(text.contains("123456789012345678901234567890"), text)
        XCTAssertTrue(text.contains("1.5e+300"), text)
    }

    func testBudgetStopsEarlyAndReportsTruncation() {
        let (text, truncated) = value(#"{"a":[1,2,3,4,5,6,7,8,9,10]}"#).prettyText(budget: 12)
        XCTAssertTrue(truncated, "a 12-char budget cannot hold this document")
        XCTAssertLessThanOrEqual(text.count, 24, "the walk must not keep going past the cap")
    }

    func testEmptyContainersStayOnOneLine() {
        let (text, _) = value(#"{"a":{},"b":[]}"#).prettyText(budget: 10_000)
        XCTAssertEqual(text, "{\n  \"a\" : {},\n  \"b\" : []\n}")
    }

    // MARK: - Size gate

    func testPayloadBetweenTwoAndTwentyMegabytesStillGetsATree() {
        let body = rows(250_000)
        XCTAssertGreaterThan(body.utf8.count, 6 * 1024 * 1024, "fixture must clear the old 2 MB cap")
        let result = presentation(body)
        XCTAssertNotNil(result.jsonRoot, "8 MB is browsable: children are built per branch")
        XCTAssertNil(result.treeNote)
    }

    func testPayloadOverTheCapStaysTextOnlyWithAnExplanation() {
        let body = rows(700_000)
        XCTAssertGreaterThan(body.utf8.count, APIResponsePresentation.treeByteLimit)
        let result = presentation(body)
        XCTAssertNil(result.jsonRoot, "parsing 20 MB+ eagerly is not worth a tree")
        XCTAssertEqual(result.treeNote, "响应体超过 20 MB，仅提供文本视图",
                       "an unavailable 树形 segment must state why")
    }

    func testLargeNonJsonBodyIsNotBlamedOnTheSizeLimit() {
        let csv = "a,b\n" + String(repeating: "1,2\n", count: 6_000_000)
        XCTAssertGreaterThan(csv.utf8.count, APIResponsePresentation.treeByteLimit)
        let result = presentation(csv)
        XCTAssertNil(result.jsonRoot)
        XCTAssertNil(result.treeNote, "it is not JSON — the size cap is not the reason")
    }

    func testDisplayTextIsCappedButTheCopyKeepsEverything() {
        let body = rows(250_000)
        let result = presentation(body)
        XCTAssertLessThanOrEqual(result.bodyDisplayText.count, 501_000)
        XCTAssertTrue(result.bodyDisplayText.contains("右键「复制整个响应体」可取得完整内容"))
        XCTAssertEqual(result.bodyRawText?.utf8.count, body.utf8.count,
                       "复制 must hand over the untouched payload")
    }

    func testBinaryBodyKeepsItsOwnPlaceholder() {
        let result = APIResponsePresentation.make(from: APIResponse(statusCode: 200, statusText: "OK",
                                                                    headers: [], body: Data([0, 1, 2, 255]),
                                                                    duration: 0, finalURL: nil, mimeType: nil))
        XCTAssertTrue(result.bodyDisplayText.contains("二进制响应"))
        XCTAssertNil(result.jsonRoot)
        XCTAssertNil(result.treeNote)
    }
}
