//
//  CleanerSafetyTests.swift
//  jj-typeTests
//
//  `CleanerSafety.isDeletable` is the last gate before a real `removeItem` /
//  `trashItem`, and its rules were each earned from a bug report (the depth floor
//  that used to reject every Desktop file, the symlink ancestry that let a
//  linked folder escape the guard). The checks consult the filesystem, so the
//  suite builds a scratch tree under the real home directory — outside `$HOME`
//  the allowed-roots guard short-circuits everything, which would make the whole
//  test vacuous.
//

import XCTest
@testable import jj_type

final class CleanerSafetyTests: XCTestCase {

    private var scratch: URL!
    private var home: String { NSHomeDirectory() }

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".jjtype-safety-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        // Only ever removes the directory this test just created.
        if let scratch, scratch.lastPathComponent.count == 36 {
            try? FileManager.default.removeItem(at: scratch)
        }
        super.tearDown()
    }

    /// A real regular file deep enough to clear the generic depth floor.
    private func makeDeepFile(_ name: String = "victim.txt") throws -> URL {
        let dir = scratch.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    // MARK: - Path-shape rejections

    func testRejectsNonFileURLs() {
        XCTAssertFalse(CleanerSafety.isDeletable(URL(string: "https://example.com/file")!))
        XCTAssertFalse(CleanerSafety.isDeletable(URL(string: "ftp://host/pub/x.zip")!))
        XCTAssertTrue(CleanerSafety.rejectionReason(for: URL(string: "https://example.com/file")!)
                          .contains("本地文件"))
    }

    func testRejectsTraversalWithoutStandardizingItAway() {
        // URL(string:) keeps `..` verbatim, so this really exercises the guard.
        let sneaky = URL(string: "file:///Users/me/Desktop/../Library/x")!
        XCTAssertEqual(sneaky.path, "/Users/me/Desktop/../Library/x")
        XCTAssertFalse(CleanerSafety.isDeletable(sneaky))
        XCTAssertFalse(CleanerSafety.isDeletable(URL(string: "file:///Users/me/Desktop/..")!))
        XCTAssertTrue(CleanerSafety.rejectionReason(for: sneaky).contains(".."))
    }

    func testRejectsEverythingOutsideTheAllowedRoots() {
        for path in ["/tmp/cache/blob.bin", "/private/var/folders/x/y/z",
                     "/usr/local/lib/node_modules/pkg/index.js",
                     "/opt/homebrew/Cellar/foo/1.0/lib/libfoo.dylib"] {
            XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: path)), path)
        }
    }

    func testRejectsProtectedExactDirectories() {
        for path in ["/", "/System", "/usr", "/Applications", "/Library", "/Users", "/Volumes",
                     home, home + "/Library", home + "/Documents", home + "/Desktop",
                     home + "/Downloads", home + "/Pictures", home + "/Movies",
                     home + "/Music", home + "/Public", home + "/Library/Caches",
                     home + "/Library/Logs", home + "/.Trash",
                     home + "/Library/Safari",
                     home + "/Library/Application Support/Microsoft Edge",
                     home + "/Library/Application Support/MobileSync/Backup",
                     home + "/Library/Developer/Xcode/DerivedData",
                     home + "/Library/Preferences/com.aigens.jj-type.plist"] {
            XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: path)), path)
            XCTAssertTrue(CleanerSafety.rejectionReason(for: URL(fileURLWithPath: path)).contains("受保护"), path)
        }
    }

    func testRejectsChildrenOfCredentialAndMailSubtrees() {
        for path in [home + "/Library/Mail/V10/MailData/Envelope Index",
                     home + "/Library/Keychains/abcdef-db.keychaindb",
                     home + "/Library/Messages/chat.db",
                     home + "/Library/Mobile Documents/com~apple~CloudDocs/a.pdf",
                     home + "/Library/Group Containers/ABCD1234.com.foo/store.sqlite",
                     home + "/Library/Application Support/JJType/downloader/index.json",
                     home + "/Library/Application Support/AddressBook/AddressBook.sqlitedb"] {
            XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: path)), path)
            XCTAssertTrue(CleanerSafety.rejectionReason(for: URL(fileURLWithPath: path)).contains("受保护"), path)
        }
    }

    func testSensitiveOverrideUnlocksSubtreeChildrenButNothingElse() {
        let mail = home + "/Library/Mail/V10/MailData/Envelope Index"
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: mail)))
        XCTAssertTrue(CleanerSafety.isDeletable(URL(fileURLWithPath: mail), allowSensitive: true),
                      "the privacy page needs browser/mail profile files")
        // The flag never bypasses the exact-path or traversal guards.
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: home), allowSensitive: true))
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: home + "/Library/Mail"),
                                                 allowSensitive: true))
        XCTAssertFalse(CleanerSafety.isDeletable(URL(string: "file:///Users/me/Library/Mail/../x")!,
                                                 allowSensitive: true))
    }

    func testNeverRemovesIndivisibleParentsButAllowsTheirChildren() {
        for path in [home + "/Library/Developer", home + "/Library/Developer/Xcode",
                     home + "/Library/Preferences", home + "/Applications",
                     home + "/Library/Application Support", home + "/Library/Containers",
                     home + "/Library/Saved Application State"] {
            XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: path)), path)
        }
        XCTAssertTrue(CleanerSafety.isDeletable(
            URL(fileURLWithPath: home + "/Library/Application Support/Leftover/Cache/db.sqlite")))
    }

    func testApplicationsFoldersOnlyAcceptBundles() {
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: "/Applications/README.txt")))
        XCTAssertTrue(CleanerSafety.isDeletable(URL(fileURLWithPath: "/Applications/OldApp.app")))
        XCTAssertFalse(CleanerSafety.isDeletable(
            URL(fileURLWithPath: "/Applications/Deep/Nested/OldApp.app/Contents")))
        XCTAssertTrue(CleanerSafety.isDeletable(URL(fileURLWithPath: home + "/Applications/Tool.app")))
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: home + "/Applications/leftover.plist")))
    }

    func testShallowHomeChildrenFallToTheDepthFloor() {
        // Only one level below $HOME and not a plain file: refused.
        XCTAssertFalse(CleanerSafety.isDeletable(URL(fileURLWithPath: home + "/Projects/todo.md")))
    }

    // MARK: - Real filesystem cases

    func testAcceptsADeepRealFileAndAPlainFileDirectlyInHome() throws {
        XCTAssertTrue(CleanerSafety.isDeletable(try makeDeepFile()))

        let topLevel = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString + ".txt")
        try Data("x".utf8).write(to: topLevel)
        defer { try? FileManager.default.removeItem(at: topLevel) }
        XCTAssertTrue(CleanerSafety.isDeletable(topLevel), "an ordinary ~/*.txt is user data")
    }

    func testRejectsADirectFolderChildOfDesktop() throws {
        let folder = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent("definitely-not-a-real-project-" + UUID().uuidString,
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(CleanerSafety.isDeletable(folder), "a project folder ON the Desktop survives")
    }

    func testRejectsSymlinksAndSymlinkAncestry() throws {
        let real = try makeDeepFile()
        let containingDir = real.deletingLastPathComponent()

        // A symlink itself.
        let fileLink = containingDir.appendingPathComponent("escape.link")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: real)
        XCTAssertFalse(CleanerSafety.isDeletable(fileLink), "the link itself is not ours to delete")
        XCTAssertTrue(CleanerSafety.rejectionReason(for: fileLink).contains("符号链接"))

        // A REAL child reached through a symlinked directory fails the
        // resolved-path comparison. The leaf must exist: `resolvingSymlinksInPath`
        // does not walk intermediate links for a missing leaf, so a path that
        // never existed is refused by the depth rule instead — and nothing that
        // does not exist can be deleted anyway.
        let dirLink = scratch.appendingPathComponent("linked-dir")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: containingDir)
        let linkedChild = dirLink.appendingPathComponent(real.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkedChild.path))
        XCTAssertFalse(CleanerSafety.isDeletable(linkedChild))
        XCTAssertEqual(CleanerSafety.rejectionReason(for: linkedChild), "路径中包含符号链接，已跳过")
    }

    func testTrashDirectChildrenAreDeletableButDeeperEntriesAreNot() {
        XCTAssertTrue(CleanerSafety.isDeletable(URL(fileURLWithPath: home + "/.Trash/Report.pdf")),
                      "emptyTrashDirectly needs exactly this shape")
        XCTAssertFalse(CleanerSafety.isDeletable(
            URL(fileURLWithPath: home + "/.Trash/Project.app/Contents/Info.plist")))
    }

    // MARK: - Selection collapsing

    func testNormalizedSelectionDropsDuplicatesAndNestedChildren() {
        let parent = URL(fileURLWithPath: home + "/Library/Caches/com.foo")
        let child = URL(fileURLWithPath: home + "/Library/Caches/com.foo/db.sqlite")
        let other = URL(fileURLWithPath: home + "/Library/Caches/com.bar")
        let result = CleanerSafety.normalizedSelection([child, parent, other, parent])
        XCTAssertEqual(Set(result.map(\.path)), Set([parent.path, other.path]),
                       "the nested child folds into its parent, duplicates collapse")

        // Order is by path length, shortest first, so a parent always precedes
        // any survivor nested below it.
        let short = URL(fileURLWithPath: home + "/Library/Caches/a")
        let long = URL(fileURLWithPath: home + "/Library/Caches/bbbb/deeper/c")
        XCTAssertEqual(CleanerSafety.normalizedSelection([long, short]).map(\.path),
                       [short.path, long.path])
        XCTAssertEqual(CleanerSafety.normalizedSelection([]).count, 0)
    }

    func testNormalizedSelectionKeepsUnrelatedAndSisterPaths() {
        let urls = ["a.pdf", "b.pdf", "archive.pdf"].map {
            URL(fileURLWithPath: home + "/Documents/" + $0)
        }
        XCTAssertEqual(CleanerSafety.normalizedSelection(urls).count, 3,
                       "a shared string prefix is not nesting")
    }

    func testNormalizedSelectionNormalizesTraversal() {
        let parent = URL(fileURLWithPath: home + "/Library/Caches/com.foo")
        let child = URL(string: "file://" + (home + "/Library/Caches/com.foo/../com.foo/db.sqlite"))!
        XCTAssertEqual(Set(CleanerSafety.normalizedSelection([parent, child]).map(\.path)),
                       Set([parent.path]))
    }
}
