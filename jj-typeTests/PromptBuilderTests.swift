//
//  PromptBuilderTests.swift
//  jj-typeTests
//
//  Hosted logic tests (`@testable import jj_type`) for the translate pipeline's
//  reply contract: `parse` decides whether a model answer lands on screen or
//  triggers the one retry, and `extractPlainText` is what stops a quick action
//  from printing raw JSON. Both are pure string functions, so the reasoning-model
//  regressions they carry (a literal `{}` reply, a prose quote swallowing the
//  object, metadata-padded answers) get pinned here instead of by hand-running
//  the hotkey against a live endpoint.
//

import XCTest
@testable import jj_type

final class PromptBuilderTests: XCTestCase {

    // MARK: - parse: the {"corrected","translation"} contract

    func testCleanObjectParses() {
        let reply = "{\"corrected\":\"I have a ticket\",\"translation\":\"我有个工单\"}"
        XCTAssertEqual(PromptBuilder.parse(reply),
                       GrammarResult(corrected: "I have a ticket", translation: "我有个工单"))
    }

    func testFencedObjectParses() {
        let fenced = "```json\n{\"corrected\":\"fixed\",\"translation\":\"修正\"}\n```"
        XCTAssertEqual(PromptBuilder.parse(fenced),
                       GrammarResult(corrected: "fixed", translation: "修正"))
    }

    func testObjectWrappedInProseParses() {
        let reply = "Sure! Here is the result:\n{\"corrected\":\"a b\",\"translation\":\"哦\"}\nHope that helps."
        XCTAssertEqual(PromptBuilder.parse(reply)?.corrected, "a b")
        XCTAssertEqual(PromptBuilder.parse(reply)?.translation, "哦")
    }

    func testProseQuoteBeforeObjectDoesNotSwallowIt() {
        // A stray `"` in the prose must NOT open a JSON string: the naive scanner
        // consumed the `{` and returned nil for the whole reply.
        let reply = "Answer:\" {\"corrected\":\"\",\"translation\":\"你好\"}"
        XCTAssertEqual(PromptBuilder.parse(reply), GrammarResult(corrected: "", translation: "你好"))
    }

    func testBracesAndEscapedQuotesInsideValuesSurvive() {
        let reply = "{\"corrected\":\"use { and } plus \\\"quoted\\\"\",\"translation\":\"格式 {x} 与 \\\"引号\\\"\"}"
        XCTAssertEqual(PromptBuilder.parse(reply)?.corrected, "use { and } plus \"quoted\"")
        XCTAssertEqual(PromptBuilder.parse(reply)?.translation, "格式 {x} 与 \"引号\"")
    }

    func testReasoningModelEmptyObjectAndEmptyFieldsReturnNil() {
        // The observed `{}`-with-the-answer-only-in-thinking reply: nil is what
        // makes AppDelegate retry once instead of rendering an empty panel.
        XCTAssertNil(PromptBuilder.parse("{}"))
        XCTAssertNil(PromptBuilder.parse("{\"corrected\":\"\",\"translation\":\"\"}"))
        XCTAssertNil(PromptBuilder.parse("{ \"corrected\" : \"  \", \"translation\" : \"  \" }"))
    }

    func testLastValidObjectWinsBecauseThinkingRehearsesEarlierOnes() {
        let reply = "Let me draft { \"corrected\": \"draft\", \"translation\": \"第一版\" } then finalize.\n"
            + "{\"corrected\":\"final\",\"translation\":\"第二版\"}"
        XCTAssertEqual(PromptBuilder.parse(reply),
                       GrammarResult(corrected: "final", translation: "第二版"))
    }

    func testLastCandidateIsSkippedWhenItDoesNotDecode() {
        // Wrong value TYPES must not shadow a valid earlier object.
        let reply = "{\"corrected\":\"ok\",\"translation\":\"好\"} {\"translation\":123}"
        XCTAssertEqual(PromptBuilder.parse(reply)?.translation, "好")
    }

    func testThinkingBlockContentIsDiscardedBeforeScanning() {
        let reply = "<think>{\"translation\":\"草稿\"}</think>{\"translation\":\"正式\"}"
        XCTAssertEqual(PromptBuilder.parse(reply)?.translation, "正式")
    }

    func testMalformedAndOverlongPlainRepliesReturnNil() {
        XCTAssertNil(PromptBuilder.parse("garbage { oops"))
        XCTAssertNil(PromptBuilder.parse(String(repeating: "很长的纯文本回答内容", count: 60)))
    }

    func testShortBraceFreeAnswerBecomesTranslation() {
        XCTAssertEqual(PromptBuilder.parse("今天天气很好"),
                       GrammarResult(corrected: "", translation: "今天天气很好"))
    }

    func testWhitespaceAroundValuesIsTrimmed() {
        let reply = "{\"corrected\":\"  sp  \",\"translation\":\"\\n换行\\n\"}"
        XCTAssertEqual(PromptBuilder.parse(reply), GrammarResult(corrected: "sp", translation: "换行"))
    }

    // MARK: - extractLastValidJSON / fence + thinking helpers

    func testExtractLastValidJSONReturnsRawSubstring() {
        let text = "a {\"translation\":\"x\"} b {\"corrected\":\"y\",\"translation\":\"z\"}"
        XCTAssertEqual(PromptBuilder.extractLastValidJSON(in: text),
                       "{\"corrected\":\"y\",\"translation\":\"z\"}")
        XCTAssertNil(PromptBuilder.extractLastValidJSON(
            in: "{\"corrected\":\"\",\"translation\":\"\"}"))
    }

    func testStripFences() {
        XCTAssertEqual(PromptBuilder.stripFences("```json\n{\"a\":1}\n```"), "{\"a\":1}")
        XCTAssertEqual(PromptBuilder.stripFences("```\n{x}\n```"), "{x}")
        XCTAssertEqual(PromptBuilder.stripFences("  plain  "), "plain")
    }

    func testStripThinkingTagsClosesAndTruncates() {
        XCTAssertEqual(PromptBuilder.stripThinkingTags("x<think>hidden</think>y"), "xy")
        // An unclosed <think> means the reply was cut off: the tail goes with it.
        XCTAssertEqual(PromptBuilder.stripThinkingTags("keep <think>dropped tail"), "keep ")
        XCTAssertEqual(PromptBuilder.stripThinkingTags("a<think>1</think>b</think>c"), "abc")
    }

    // MARK: - extractPlainText (quick actions)

    func testPlainTextSingleEntryObjectUnwrapsValue() {
        XCTAssertEqual(PromptBuilder.extractPlainText("{\"response\":\"润色后的文字\"}"), "润色后的文字")
        XCTAssertEqual(PromptBuilder.extractPlainText("{\"rewritten_text\":\"better\"}"), "better")
    }

    func testPlainTextAnswerInKeyShape() {
        // "{"<the answer>": """}" — a single EMPTY value yields the key instead.
        XCTAssertEqual(PromptBuilder.extractPlainText("{\"这里就是答案\":\"\"}"), "这里就是答案")
    }

    func testPlainTextSingleEntryObjectWithNonStringIsNotUnwrapped() {
        let raw = "{\"answer\":{\"nested\":1}}"
        XCTAssertEqual(PromptBuilder.extractPlainText(raw), raw)
    }

    func testPlainTextMultiEntryOnlyViaKnownAnswerKey() {
        XCTAssertEqual(PromptBuilder.extractPlainText("{\"translation\":\"译文\",\"lang\":\"en\"}"), "译文")
        // Metadata padded with numbers / bools used to fail the whole
        // [String: String] cast and leave raw JSON on screen.
        XCTAssertEqual(PromptBuilder.extractPlainText(
            "{\"text\":\"答案\",\"confidence\":0.9,\"ok\":true}"), "答案")
    }

    func testPlainTextMultiEntryWithoutAnswerKeyStaysUntouched() {
        // Polishing a JSON snippet must not be mangled into one of its values.
        let json = "{\"id\":1,\"name\":\"保留结构\",\"tags\":[\"a\"]}"
        XCTAssertEqual(PromptBuilder.extractPlainText(json), json)
    }

    func testPlainTextPassesPlainTextThrough() {
        XCTAssertEqual(PromptBuilder.extractPlainText("  改写结果 here  "), "改写结果 here")
        XCTAssertEqual(PromptBuilder.extractPlainText("{ 坏掉的 JSON"), "{ 坏掉的 JSON")
    }

    func testPlainTextFencedAndProseWrapped() {
        XCTAssertEqual(PromptBuilder.extractPlainText("```json\n{\"response\":\"Hi\"}\n```"), "Hi")
        XCTAssertEqual(PromptBuilder.extractPlainText("Result: {\"output\":\"done\"} ok"), "done")
    }

    func testPlainTextPrefersLastCandidate() {
        let reply = "{\"response\":\"第一版\"} 修正后 {\"response\":\"第二版\"}"
        XCTAssertEqual(PromptBuilder.extractPlainText(reply), "第二版")
    }

    // MARK: - Prompt language branches

    func testEveryPromptCarriesTheJSONContract() {
        for mode in [TranslateMode.translate, .correctAndTranslate] {
            for language in [DetectedLanguage.english, .chinese, .mixed, .other] {
                let prompt = PromptBuilder.systemPrompt(mode: mode, language: language)
                XCTAssertTrue(prompt.contains("{\"corrected\":"),
                              "missing JSON shape for \(mode)/\(language)")
                XCTAssertTrue(prompt.contains("ONE single JSON object"))
            }
        }
    }

    func testTranslateOnEnglishTargetsChineseAndRepairsSpellingOnly() {
        let prompt = PromptBuilder.systemPrompt(mode: .translate, language: .english)
        XCTAssertTrue(prompt.contains("misspelled"))
        XCTAssertTrue(prompt.contains("Do NOT"))
        // ⌥D must not turn into the ⌥E grammar rewrite.
        XCTAssertFalse(prompt.contains("Rewrite it into correct, natural English"))
    }

    func testTranslateOnChineseAndMixedShareTheEnglishTarget() {
        let chinese = PromptBuilder.systemPrompt(mode: .translate, language: .chinese)
        let mixed = PromptBuilder.systemPrompt(mode: .translate, language: .mixed)
        XCTAssertEqual(chinese, mixed)
        XCTAssertTrue(chinese.contains("idiomatic English"))
        XCTAssertFalse(chinese.contains("misspelled"))
    }

    func testTranslateOnOtherLanguageTargetsChinese() {
        let prompt = PromptBuilder.systemPrompt(mode: .translate, language: .other)
        XCTAssertTrue(prompt.contains("idiomatic Chinese"))
    }

    func testCorrectAndTranslateOnEnglishAsksForNaturalization() {
        let prompt = PromptBuilder.systemPrompt(mode: .correctAndTranslate, language: .english)
        XCTAssertTrue(prompt.contains("Rewrite it into correct, natural English"))
        XCTAssertTrue(prompt.contains("translate the corrected English into Chinese"))
    }

    func testCorrectAndTranslateSkipsGrammarForNonEnglishSources() {
        for language: DetectedLanguage in [.chinese, .mixed, .other] {
            let prompt = PromptBuilder.systemPrompt(mode: .correctAndTranslate, language: language)
            XCTAssertTrue(prompt.contains("\"corrected\" must be an empty string"),
                          "grammar correction must stay off for \(language)")
        }
    }

    func testUserPromptEmbedsSourceAndDiffersByMode() {
        let text = "hello wrold 测试"
        XCTAssertTrue(PromptBuilder.userPrompt(text: text, mode: .translate).contains(text))
        XCTAssertTrue(PromptBuilder.userPrompt(text: text, mode: .correctAndTranslate).contains(text))
        XCTAssertNotEqual(PromptBuilder.userPrompt(text: text, mode: .translate),
                          PromptBuilder.userPrompt(text: text, mode: .correctAndTranslate))
    }
}
