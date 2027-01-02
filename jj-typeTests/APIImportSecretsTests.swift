//
//  APIImportSecretsTests.swift
//  jj-typeTests
//
//  The import path must never persist a credential as request data: an inline
//  `Authorization` header from a Postman export or a pasted cURL command would
//  otherwise land in UserDefaults in plaintext and survive every redaction the
//  exporter offers. These tests pin the SPLIT — which row moves, which row stays,
//  and that what stays is never silently dropped — because a wrong strip here
//  breaks a working request in a way the user only discovers as a 401.
//

import XCTest
@testable import jj_type

final class APIImportSecretsTests: XCTestCase {

    private let token = "sk-live-abcdef123456"

    private func spec(_ url: String = "https://api.example.com/v1/chat",
                      headers: [APIHeader] = []) -> APIRequestSpec {
        APIRequestSpec(url: url, headers: headers)
    }

    // MARK: - Authorization header

    func testBearerHeaderBecomesBearerProfileAndLeavesNoSecretBehind() {
        let input = spec(headers: [APIHeader(enabled: true, key: "Authorization",
                                             value: "Bearer \(token)")])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Chat 凭证")
        XCTAssertTrue(outcome.spec.headers.isEmpty, "the credential row must be gone")
        XCTAssertEqual(outcome.spec.authProfileID, outcome.profile?.id)
        XCTAssertEqual(outcome.profile?.metadata.type, .bearer)
        XCTAssertEqual(outcome.profile?.bearerToken, token)
        XCTAssertTrue(outcome.keptInline.isEmpty)
        // Nothing secret may remain anywhere in the persisted spec.
        let data = try? JSONEncoder().encode(outcome.spec)
        XCTAssertFalse(String(data: data ?? Data(), encoding: .utf8)?.contains(token) ?? false)
    }

    func testBasicHeaderDecodesIntoUsernameAndPassword() {
        let encoded = Data("alice:s3cret".utf8).base64EncodedString()
        let input = spec(headers: [APIHeader(key: "authorization", value: "Basic \(encoded)")])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Basic")
        XCTAssertEqual(outcome.profile?.metadata.type, .basic)
        XCTAssertEqual(outcome.profile?.metadata.username, "alice")
        XCTAssertEqual(outcome.profile?.basicPassword, "s3cret")
    }

    func testUndecodableBasicFallsBackToCustomHeaderAndKeepsTheLiteral() {
        let input = spec(headers: [APIHeader(key: "Authorization", value: "Basic not-base64!!")])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Broken")
        XCTAssertEqual(outcome.profile?.metadata.type, .customHeaders)
        let row = try? XCTUnwrap(outcome.profile?.metadata.customHeaders.first)
        XCTAssertEqual(row?.key, "Authorization")
        XCTAssertEqual(row.flatMap { outcome.profile?.customValues[$0.id] }, "Basic not-base64!!")
    }

    func testUnknownAuthorizationSchemeStaysByteIdenticalAsCustomHeader() {
        let value = "AWS4-HMAC-SHA256 Credential=abc/20260101"
        let input = spec(headers: [APIHeader(key: "Authorization", value: value)])
        let outcome = APIImportSecrets.extract(from: input, profileName: "AWS")
        let row = try? XCTUnwrap(outcome.profile?.metadata.customHeaders.first)
        XCTAssertEqual(row?.key, "Authorization")
        XCTAssertEqual(row.flatMap { outcome.profile?.customValues[$0.id] }, value)
    }

    // MARK: - Other credential rows

    func testSingleApiKeyHeaderBecomesApiKeyProfile() {
        let input = spec(headers: [APIHeader(key: "X-Api-Key", value: token)])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Key")
        XCTAssertEqual(outcome.profile?.metadata.type, .apiKey)
        XCTAssertEqual(outcome.profile?.metadata.apiKeyName, "X-Api-Key")
        XCTAssertEqual(outcome.profile?.metadata.apiKeyLocation, .header)
        XCTAssertEqual(outcome.profile?.apiKeyValue, token)
    }

    func testCredentialQueryParamMovesOutOfTheStoredUrl() {
        let input = spec("https://api.example.com/v1/chat?mode=fast&api_key=\(token)")
        let outcome = APIImportSecrets.extract(from: input, profileName: "Query")
        XCTAssertFalse(outcome.spec.url.contains(token), "the URL must no longer carry the key")
        XCTAssertTrue(outcome.spec.url.contains("mode=fast"), "the non-secret param must survive")
        XCTAssertEqual(outcome.profile?.metadata.apiKeyLocation, .query)
        XCTAssertEqual(outcome.profile?.apiKeyValue, token)
    }

    func testNonCredentialQueryParamsAreLeftUntouched() {
        let input = spec("https://api.example.com/v1/chat?q=\(token)")
        let outcome = APIImportSecrets.extract(from: input, profileName: "Nope")
        XCTAssertNil(outcome.profile)
        XCTAssertEqual(outcome.spec.url, input.url)
        XCTAssertNil(outcome.spec.authProfileID)
    }

    // MARK: - One profile per request

    func testSecondCredentialStaysInlineInsteadOfBeingDropped() {
        let input = spec(headers: [
            APIHeader(key: "Authorization", value: "Bearer \(token)"),
            APIHeader(key: "X-Api-Key", value: "secondary-key"),
        ])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Two")
        XCTAssertEqual(outcome.profile?.metadata.type, .bearer)
        XCTAssertEqual(outcome.spec.headers.map(\.key), ["X-Api-Key"],
                       "a key the profile cannot hold must remain part of the request")
        XCTAssertEqual(outcome.keptInline, ["X-Api-Key"])
    }

    func testMultipleCredentialHeadersCollapseIntoOneCustomProfile() {
        let input = spec(headers: [
            APIHeader(key: "X-Api-Key", value: "one"),
            APIHeader(key: "X-Auth-Token", value: "two"),
        ])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Many")
        XCTAssertEqual(outcome.profile?.metadata.type, .customHeaders)
        XCTAssertEqual(outcome.profile?.metadata.customHeaders.map(\.key), ["X-Api-Key", "X-Auth-Token"])
        XCTAssertTrue(outcome.spec.headers.isEmpty)
    }

    func testDisabledRowsAreIgnored() {
        let input = spec(headers: [APIHeader(enabled: false, key: "Authorization", value: "Bearer x")])
        XCTAssertNil(APIImportSecrets.extract(from: input, profileName: "Off").profile)
    }

    func testDisabledAuthorizationIsNotRevivedIntoALiveProfile() {
        let input = spec(headers: [
            APIHeader(enabled: false, key: "Authorization", value: "Bearer \(token)"),
            APIHeader(key: "X-Api-Key", value: "live-key"),
        ])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Mixed")
        XCTAssertEqual(outcome.profile?.metadata.type, .apiKey,
                       "only the enabled row may become an active credential")
        XCTAssertEqual(outcome.spec.headers.map(\.key), ["Authorization"],
                       "the disabled row stays a (disabled) header row")
    }

    // MARK: - Tree walk

    func testTreeWalkRewritesNestedFoldersAndKeepsIds() {
        let request = APISavedRequest(name: "Chat",
                                      spec: spec(headers: [APIHeader(key: "Authorization",
                                                                     value: "Bearer \(token)")]))
        let folder = APIFolder(name: "Inner", requests: [request])
        let collection = APICollection(name: "Demo", folders: [folder])
        let outcome = APIImportSecrets.extract(from: [collection])
        let moved = try? XCTUnwrap(outcome.collections.first?.folders.first?.requests.first)
        XCTAssertEqual(moved?.id, request.id, "the sidebar selection must survive")
        XCTAssertEqual(moved?.spec.authProfileID, outcome.profiles.first?.id)
        XCTAssertEqual(outcome.profiles.count, 1)
        XCTAssertEqual(outcome.notes.count, 1)
        XCTAssertTrue(outcome.notes[0].contains("Chat"))
    }

    // MARK: - Garbage collection

    private func meta(_ name: String, imported: Bool) -> APIAuthProfileMetadata {
        APIAuthProfileMetadata(name: name, type: .bearer, imported: imported)
    }

    private func wired(name: String, profileID: UUID?) -> APISavedRequest {
        var request = spec()
        request.authProfileID = profileID
        return APISavedRequest(name: name, spec: request)
    }

    func testReferenceSweepFindsNestedFoldersToo() {
        let kept = UUID()
        let stray = UUID()
        let inner = APIFolder(name: "Inner", requests: [wired(name: "Deep", profileID: kept)])
        let outer = APIFolder(name: "Outer", requests: [wired(name: "Loose", profileID: stray)],
                              folders: [inner])
        let collection = APICollection(name: "Demo", folders: [outer])
        let referenced = APIImportSecrets.referencedProfileIDs(in: [collection])
        XCTAssertEqual(referenced, [kept, stray], "a nested request counts as a reference")
    }

    func testOnlyUnreferencedImportedProfilesAreCollected() {
        let manual = meta("手动", imported: false)
        let liveImport = meta("导入（仍在用）", imported: true)
        let deadImport = meta("导入（无人引用）", imported: true)
        let doomed = APIImportSecrets.collectDeletions(profiles: [manual, liveImport, deadImport],
                                                      referenced: [liveImport.id])
        XCTAssertEqual(doomed, [deadImport.id],
                       "a reusable manual profile and a referenced import both survive")
    }

    func testDeletingACollectionColumnsItsOwnImportsAndNothingElse() {
        let shared = meta("共用", imported: false)
        let demoImport = meta("Demo 导入", imported: true)
        let otherImport = meta("Other 导入", imported: true)
        let demo = APICollection(name: "Demo",
                                 requests: [wired(name: "A", profileID: demoImport.id)])
        let other = APICollection(name: "Other",
                                  requests: [wired(name: "B", profileID: otherImport.id),
                                             wired(name: "C", profileID: shared.id)])
        // The user deletes 集合「Demo」.
        let survivor = [other]
        let doomed = APIImportSecrets.collectDeletions(
            profiles: [shared, demoImport, otherImport],
            referenced: APIImportSecrets.referencedProfileIDs(in: survivor))
        XCTAssertEqual(doomed, [demoImport.id])
    }

    func testImportedFlagDefaultsToFalseForProfilesSavedBeforeThisVersion() {
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"Old","type":"bearer"}"#
            .data(using: .utf8) ?? Data()
        let decoded = try? JSONDecoder().decode(APIAuthProfileMetadata.self, from: legacy)
        XCTAssertEqual(decoded?.type, .bearer, "the legacy payload itself must still decode")
        XCTAssertEqual(decoded?.imported, false, "an old record is never auto-deleted")
    }

    func testImportedFlagSurvivesARoundTrip() {
        let profile = meta("Imported", imported: true)
        let data = try? JSONEncoder().encode(profile)
        let decoded = try? JSONDecoder().decode(APIAuthProfileMetadata.self, from: data ?? Data())
        XCTAssertEqual(decoded, profile)
    }

    // MARK: - Round trip through the resolver

    func testMovedCredentialProducesTheSameHeaderTheImporterFound() {
        let input = spec(headers: [APIHeader(key: "Authorization", value: "Bearer \(token)")])
        let outcome = APIImportSecrets.extract(from: input, profileName: "Round")
        guard let profile = outcome.profile else { return XCTFail("expected a profile") }
        let injections = APIAuthResolver.injections(profile)
        XCTAssertEqual(injections.first?.name, "Authorization")
        XCTAssertEqual(injections.first?.realValue, "Bearer \(token)")
        XCTAssertEqual(injections.first?.redactedValue, "Bearer <YOUR_TOKEN>")
    }
}
