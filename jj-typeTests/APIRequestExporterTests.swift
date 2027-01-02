//
//  APIRequestExporterTests.swift
//  jj-typeTests
//
//  The exporter turns a request plus resolved auth into copy-paste code. Two
//  properties matter and are easy to break silently: the REDACTED form must carry
//  no secret anywhere (it is what lands in a screenshot, an issue, or a chat
//  message), and the executable form must still run — bare host gaining a scheme,
//  a raw body carrying its Content-Type, an auth header not shadowing the user's
//  own. Both are pure string work over one `ExportableRequest`, so they are
//  pinned here rather than by eye in the window.
//

import XCTest
@testable import jj_type

final class APIRequestExporterTests: XCTestCase {

    private let secret = "sk-super-secret-value-1234"

    private func bearer(prefix: String = "Bearer ", envVar: String = "JJ_API_KEY",
                        placeholder: String = "<YOUR_TOKEN>") -> APIAuthInjection {
        APIAuthInjection(target: .header, name: "Authorization", prefix: prefix,
                         secret: secret, envVar: envVar, placeholder: placeholder)
    }

    private func apiKeyQuery() -> APIAuthInjection {
        APIAuthInjection(target: .query, name: "api_key", prefix: "",
                         secret: secret, envVar: "JJ_API_KEY", placeholder: "<YOUR_TOKEN>")
    }

    private func spec(_ method: HTTPMethod = .post,
                      url: String = "https://api.example.com/v1/chat",
                      headers: [APIHeader] = []) -> APIRequestSpec {
        APIRequestSpec(method: method, url: url, headers: headers)
    }

    // MARK: - cURL

    func testRedactedCurlCarriesNoSecretAndKeepsTheLiteralPrefix() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        let out = APIRequestExporter.curl(request, redact: true)
        XCTAssertFalse(out.contains(secret), "a redacted export must never contain the key")
        XCTAssertTrue(out.contains("Authorization: Bearer <YOUR_TOKEN>"))
        XCTAssertTrue(out.hasPrefix("curl -X POST"))
        // One argument per continued line, no dangling backslash.
        XCTAssertFalse(out.hasSuffix("\\"))
        for line in out.split(separator: "\n").dropFirst() {
            XCTAssertTrue(line.hasPrefix("  "), "continuation lines stay indented: \(line)")
        }
    }

    func testFullCurlInlinesTheRealSecret() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        let out = APIRequestExporter.curl(request, redact: false)
        XCTAssertTrue(out.contains("Authorization: Bearer " + secret))
    }

    func testCurlQueryInjectionIsRedactedToo() {
        let request = APIRequestExporter.effective(spec: spec(url: "https://api.example.com/v1"),
                                                  injections: [apiKeyQuery()])
        let redacted = APIRequestExporter.curl(request, redact: true)
        XCTAssertTrue(redacted.contains("api_key=<YOUR_TOKEN>"), redacted)
        XCTAssertFalse(redacted.contains(secret))
        XCTAssertTrue(APIRequestExporter.curl(request, redact: false).contains(secret))
    }

    func testAuthHeaderDoesNotShadowAUserHeaderOfTheSameName() {
        let userHeader = APIHeader(key: "authorization", value: "Bearer my-own-token")
        let request = APIRequestExporter.effective(spec: spec(headers: [userHeader]),
                                                   injections: [bearer()])
        let authHeaders = request.headers.filter { $0.name.lowercased() == "authorization" }
        XCTAssertEqual(authHeaders.count, 1)
        XCTAssertEqual(authHeaders.first?.realValue, "Bearer my-own-token")
        XCTAssertEqual(authHeaders.first?.isSecret, true)
        XCTAssertFalse(APIRequestExporter.curl(request, redact: false).contains(secret),
                       "the user's explicit header wins, so their key must not leak in")
        let redacted = APIRequestExporter.curl(request, redact: true)
        XCTAssertFalse(redacted.contains("my-own-token"), redacted)
        XCTAssertTrue(redacted.contains("authorization: Bearer <YOUR_AUTHORIZATION>"), redacted)
    }

    func testShellEscapingSurvivesAnEmbeddedQuote() {
        XCTAssertEqual(APIRequestExporter.shellEscape("it's"), #"it'\''s"#)
        let request = APIRequestExporter.effective(
            spec: spec(headers: [APIHeader(key: "X-Note", value: "a'b")]), injections: [])
        XCTAssertTrue(APIRequestExporter.curl(request, redact: true).contains(#"X-Note: a'\''b"#))
    }

    // MARK: - Body shapes

    func testRawBodyAddsItsContentTypeOnlyWhenTheUserDidNotSetOne() {
        var json = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        json.bodyMode = .raw
        json.rawBody = "{\"a\":1}"
        json.rawFormat = .json
        var withHeader = json
        withHeader.headers = [APIHeader(key: "Content-Type", value: "application/json; charset=utf-8")]

        let plain = APIRequestExporter.curl(APIRequestExporter.effective(spec: json, injections: []),
                                            redact: true)
        XCTAssertTrue(plain.contains("--header 'Content-Type: application/json'"), plain)
        XCTAssertTrue(plain.contains("--data-raw '{\"a\":1}'"))

        let mine = APIRequestExporter.curl(APIRequestExporter.effective(spec: withHeader, injections: []),
                                           redact: true)
        XCTAssertEqual(mine.components(separatedBy: "\n").filter { $0.contains("Content-Type") }.count, 1,
                       "no duplicate Content-Type")
    }

    func testFormUrlEncodedAndBinaryUseTheirOwnFlags() {
        var form = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        form.bodyMode = .urlEncoded
        form.urlEncoded = [APIBodyField(key: "q", value: "a b"),
                           APIBodyField(enabled: false, key: "off", value: "x"),
                           APIBodyField(key: "", value: "ignored")]
        let formOut = APIRequestExporter.curl(APIRequestExporter.effective(spec: form, injections: []),
                                              redact: true)
        XCTAssertTrue(formOut.contains("--data-urlencode 'q=a b'"), formOut)
        XCTAssertFalse(formOut.contains("off"))
        XCTAssertFalse(formOut.contains("ignored"))
        XCTAssertFalse(formOut.contains("--header 'Content-Type"), "form modes set their own type")

        var binary = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        binary.bodyMode = .binary
        binary.binaryFilePath = "/tmp/upload.bin"
        let binaryOut = APIRequestExporter.curl(APIRequestExporter.effective(spec: binary, injections: []),
                                                redact: true)
        XCTAssertTrue(binaryOut.contains("--data-binary '@/tmp/upload.bin'"), binaryOut)
    }

    func testFormDataRendersInEveryLanguage() {
        var model = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        model.bodyMode = .formData
        model.formData = [APIBodyField(key: "file", value: "report.pdf")]
        let request = APIRequestExporter.effective(spec: model, injections: [])
        XCTAssertTrue(APIRequestExporter.curl(request, redact: true).contains("-F 'file=report.pdf'"))
        XCTAssertTrue(APIRequestExporter.python(request, redact: true).contains(#"files={"file": (None, "report.pdf")}"#))
        XCTAssertTrue(APIRequestExporter.javascript(request, redact: true)
            .contains(#"fd.append("file", "report.pdf");"#))
    }

    // MARK: - Python

    func testRedactedPythonReadsTheSecretFromAnEnvironmentVariable() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        let out = APIRequestExporter.python(request, redact: true)
        XCTAssertFalse(out.contains(secret))
        XCTAssertTrue(out.contains("import os"), "os is only imported when a secret is redacted")
        XCTAssertTrue(out.contains(#""Authorization": "Bearer " + os.environ["JJ_API_KEY"]"#), out)
        XCTAssertTrue(out.contains(#"response = requests.request("POST", url, headers=headers)"#), out)
    }

    func testPythonOmitsOsAndUsesTheLiteralKeyWhenUnredacted() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        let out = APIRequestExporter.python(request, redact: false)
        XCTAssertFalse(out.contains("import os"))
        XCTAssertTrue(out.contains("\"Bearer " + secret + "\""), out)
    }

    func testPythonQuerySecretGoesToParamsNotURL() {
        let request = APIRequestExporter.effective(spec: spec(url: "https://api.example.com/v1"),
                                                   injections: [apiKeyQuery()])
        let out = APIRequestExporter.python(request, redact: true)
        XCTAssertTrue(out.contains("params = {"), out)
        XCTAssertTrue(out.contains(#"url = "https://api.example.com/v1""#), "the url stays clean")
        XCTAssertTrue(out.contains(#"params=params"#))
    }

    func testPythonBinaryOpensTheFile() {
        var model = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        model.bodyMode = .binary
        model.binaryFilePath = "/tmp/upload.bin"
        XCTAssertTrue(APIRequestExporter.python(
            APIRequestExporter.effective(spec: model, injections: []), redact: true)
            .contains(#"data=open("/tmp/upload.bin", "rb").read()"#))
    }

    // MARK: - JavaScript

    func testRedactedJavaScriptUsesProcessEnv() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        let out = APIRequestExporter.javascript(request, redact: true)
        XCTAssertFalse(out.contains(secret))
        XCTAssertTrue(out.contains(#"const headers = {"#), out)
        XCTAssertTrue(out.contains(#""Authorization": "Bearer " + process.env.JJ_API_KEY"#), out)
        XCTAssertTrue(out.contains(#"method: "POST""#))
    }

    func testJavaScriptQuerySecretUsesSearchParams() {
        let request = APIRequestExporter.effective(spec: spec(url: "https://api.example.com/v1"),
                                                   injections: [apiKeyQuery()])
        let redacted = APIRequestExporter.javascript(request, redact: true)
        XCTAssertTrue(redacted.contains("const url = new URL(\"https://api.example.com/v1\");"), redacted)
        XCTAssertTrue(redacted.contains("url.searchParams.append(\"api_key\", process.env.JJ_API_KEY);"), redacted)
        XCTAssertFalse(redacted.contains(secret))
        XCTAssertFalse(APIRequestExporter.javascript(request, redact: false).contains("process.env"))
    }

    func testJavaScriptBinaryRequiresFileSystemImport() {
        var model = APIRequestSpec(method: .post, url: "https://api.example.com/v1")
        model.bodyMode = .binary
        model.binaryFilePath = "/tmp/upload.bin"
        let out = APIRequestExporter.javascript(
            APIRequestExporter.effective(spec: model, injections: []), redact: true)
        XCTAssertTrue(out.contains("const fs = require(\"fs\");"), out)
        XCTAssertTrue(out.contains("body: fs.readFileSync(\"/tmp/upload.bin\")"), out)
    }

    func testJavaScriptUrlLiteralWhenThereIsNoQueryInjection() {
        let request = APIRequestExporter.effective(spec: spec(), injections: [bearer()])
        XCTAssertTrue(APIRequestExporter.javascript(request, redact: true)
                      .contains("const url = \"https://api.example.com/v1/chat\";"))
    }

    // MARK: - URL normalization

    func testBareHostGainsASchemeSoTheExportedCommandRuns() {
        let request = APIRequestExporter.effective(
            spec: spec(url: "api.example.com/v1/chat"), injections: [])
        XCTAssertTrue(request.url.hasPrefix("http://"), request.url)
        XCTAssertTrue(APIRequestExporter.curl(request, redact: true).contains("'http://api.example.com/v1/chat'"))
    }

    func testHttpsURLIsLeftExactlyAsTyped() {
        let request = APIRequestExporter.effective(
            spec: spec(url: "https://api.example.com/v1?x=1"), injections: [])
        XCTAssertEqual(request.url, "https://api.example.com/v1?x=1")
    }

    // MARK: - One-call render

    func testRenderDispatchesToTheRequestedLanguage() {
        let model = spec()
        let injections = [bearer()]
        XCTAssertTrue(APIRequestExporter.render(.curl, spec: model, injections: injections, redact: true)
                      .hasPrefix("curl -X POST"))
        XCTAssertTrue(APIRequestExporter.render(.python, spec: model, injections: injections, redact: true)
                      .hasPrefix("import requests"))
        XCTAssertTrue(APIRequestExporter.render(.javascript, spec: model, injections: injections, redact: true)
                      .contains("await fetch(url"))
    }

    func testLiteralInjectionIsNeverRedactedAway() {
        // A non-secret injection (e.g. a fixed tenant header) has no placeholder;
        // redaction must leave it intact or the code stops working.
        let literal = APIAuthInjection(target: .header, name: "X-tenant", prefix: "acme",
                                       secret: nil, envVar: "", placeholder: "")
        let request = APIRequestExporter.effective(spec: spec(), injections: [literal])
        let out = APIRequestExporter.curl(request, redact: true)
        XCTAssertTrue(out.contains("X-tenant: acme"), out)
        XCTAssertTrue(APIRequestExporter.python(request, redact: true).contains(#""X-tenant": "acme""#))
        XCTAssertFalse(APIRequestExporter.python(request, redact: true).contains("import os"))
    }
}
