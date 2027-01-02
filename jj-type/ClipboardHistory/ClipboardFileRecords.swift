//
//  ClipboardFileRecords.swift
//  jj-type
//
//  File payloads in the clipboard history. NOTHING is copied into the store: a
//  file entry is a list of paths + metadata, so a 20 GB Finder copy costs a few
//  hundred bytes of index. Pasting writes real file-URL pasteboard items back,
//  which is what makes ⌘V into Finder work (a path string would not).
//

import AppKit

/// One file inside a file entry. Hand-decoded with `decodeIfPresent` per key so
/// a record written by a future build still loads instead of taking the whole
/// index down with it.
nonisolated struct ClipboardFileRecord: Codable, Equatable, Hashable, Sendable {
    var name: String
    var path: String
    var isDirectory: Bool
    /// Bytes, `nil` while unresolved (or when a folder walk ran out of budget).
    var size: Int64?

    init(name: String, path: String, isDirectory: Bool = false, size: Int64? = nil) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
    }

    init(url: URL) {
        path = url.path
        name = url.lastPathComponent
        isDirectory = false
        size = nil
    }

    private enum CodingKeys: String, CodingKey {
        case name, path, isDirectory, size
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isDirectory = try container.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encode(name, forKey: .name)
        try container.encode(isDirectory, forKey: .isDirectory)
        try container.encodeIfPresent(size, forKey: .size)
    }

    var url: URL { URL(fileURLWithPath: path) }

    /// Falls back to the path's leaf for a record written without a name.
    var displayName: String {
        name.isEmpty ? url.lastPathComponent : name
    }
}

@MainActor
enum ClipboardFileCapture {
    /// Records kept per entry. Beyond this the entry still lists the first
    /// `maxFilesPerEntry` files and reports the real total.
    static let maxFilesPerEntry = 200
    /// Read ceiling: an index row of 10 000 paths would bloat index.json for no
    /// benefit (and paste only ever needs the list Finder itself would carry).
    private static let readCeiling = 500

    /// Legacy NeXT file-list type — the reliable "this is a file copy" marker.
    nonisolated static let legacyFileListType = NSPasteboard.PasteboardType("NSFilenamesPboardType")

    /// AppKit exposes no Swift constant for this one; it is the UTI Finder writes
    /// next to a file URL so receivers can show a friendly name.
    nonisolated static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    /// Classifies the pasteboard as a Finder-style file copy.
    ///
    /// Rules, in order (a payload must clear every one of them):
    ///  1. it carries `NSFilenamesPboardType` **or** `public.file-url` — otherwise
    ///     it is not a file copy at all;
    ///  2. when it ALSO carries image bits, only the legacy file list is enough to
    ///     win: Preview / Safari 「拷贝图像」 put a temp file URL next to the image,
    ///     and the IMAGE entry is the one that survives that file disappearing.
    ///     Finder's own copy of an image file writes the legacy list too, so it
    ///     still lands as a file entry;
    ///  3. at least one decodable `file://` URL.
    ///
    /// NSPasteboard is main-thread-affine, hence the main-actor boundary here;
    /// the stat work is split off to `metadata(for:deadline:)`.
    static func fileURLs(in pasteboard: NSPasteboard,
                         types: [NSPasteboard.PasteboardType]) -> [URL]? {
        let hasFileList = types.contains(legacyFileListType)
        let hasFileURL = types.contains(.fileURL)
        guard hasFileList || hasFileURL else { return nil }

        let hasImage = pasteboard.data(forType: .png) != nil
            || pasteboard.data(forType: .tiff) != nil
        if hasImage && !hasFileList { return nil }

        var urls: [URL] = []
        let decoded = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]
        urls = decoded ?? []
        if urls.isEmpty {
            // Some writers only set the modern type; read it per item.
            for item in pasteboard.pasteboardItems ?? [] {
                guard let raw = item.string(forType: .fileURL),
                      let url = URL(string: raw), url.isFileURL else { continue }
                urls.append(url)
            }
        }

        var seen = Set<String>()
        var unique: [URL] = []
        for url in urls where seen.insert(url.standardizedFileURL.path).inserted {
            guard !url.path.isEmpty, url.path != "/" else { continue }
            unique.append(url.standardizedFileURL)
            if unique.count >= readCeiling { break }
        }
        return unique.isEmpty ? nil : unique
    }

    /// Builds the pasteback items: one item per file carrying `public.file-url`
    /// (+ `public.url-name`), and on the first item the legacy file list holding
    /// every path, which is what older apps still read.
    nonisolated static func pasteboardItems(
        for urls: [URL],
        markerType: NSPasteboard.PasteboardType) -> [NSPasteboardItem] {
        let paths = urls.map(\.path)
        return urls.enumerated().map { index, url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setString(url.lastPathComponent, forType: Self.urlNameType)
            if index == 0 {
                item.setPropertyList(paths, forType: legacyFileListType)
            }
            // Same politeness the text/image write-backs use: our write is
            // ephemeral and must not pollute other clipboard managers.
            item.setData(Data(), forType: markerType)
            return item
        }
    }

    // MARK: - Off-main metadata

    nonisolated struct Metadata: Sendable {
        var isDirectory: Bool
        var size: Int64?
    }

    /// Stats every path, bounded by `deadline`. Runs in a detached task: a
    /// folder's recursive size can take seconds, and the main thread is where the
    /// user is typing.
    nonisolated static func metadata(for urls: [URL], deadline: Date) -> [String: Metadata] {
        var result: [String: Metadata] = [:]
        result.reserveCapacity(urls.count)
        for url in urls {
            var isDirectory = false
            var size: Int64?
            if let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey]) {
                isDirectory = values.isDirectory ?? false
                if !isDirectory {
                    size = values.fileSize.map(Int64.init)
                        ?? values.totalFileAllocatedSize.map(Int64.init)
                }
            } else if FileManager.default.fileExists(atPath: url.path) {
                // Symlinks / exotic URLs: fall back to the plain attributes.
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                isDirectory = (attributes?[.type] as? FileAttributeType) == .typeDirectory
                size = (attributes?[.size] as? NSNumber)?.int64Value
            }
            if isDirectory, Date() < deadline {
                size = directorySize(of: url, deadline: deadline)
            }
            result[url.standardizedFileURL.path] = Metadata(isDirectory: isDirectory, size: size)
            if Date() >= deadline { break }
        }
        return result
    }

    /// Bounded recursive size: stops at the deadline or after 20 000 entries and
    /// reports `nil` rather than a wrong number. `enumerator` yields NSURL, never
    /// String (the `as? String` mistake that made every folder read 0 bytes).
    private nonisolated static func directorySize(of url: URL, deadline: Date) -> Int64? {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                      .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return nil
        }
        var total: Int64 = 0
        var visited = 0
        for case let child as URL in walker {
            visited += 1
            if visited > 20_000 || Date() >= deadline { return nil }
            guard let values = try? child.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }
}

/// Finder icons for file rows, cached: `icon(forFile:)` decodes an .icns every
/// call and the panel redraws rows on every keystroke.
@MainActor
final class ClipboardFileIcons {
    static let shared = ClipboardFileIcons()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 300
    }

    func icon(for path: String) -> NSImage? {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 24, height: 24)
        cache.setObject(icon, forKey: key)
        return icon
    }
}
