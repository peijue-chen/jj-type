//
//  HLSPlaylist.swift
//  jj-type
//
//  Minimal HLS (m3u8) support: master-variant selection, media playlist
//  parsing, AES-128 segment decryption (CommonCrypto) and the small fetch
//  helper used by both the probe and the engine. VOD only — a playlist
//  without #EXT-X-ENDLIST is rejected instead of being chased forever.
//

import CommonCrypto
import Foundation

nonisolated struct HLSKey: Sendable, Equatable {
    enum Method: Sendable, Equatable {
        case none
        case aes128
    }

    var method: Method
    var uri: URL?
    var iv: Data?
}

nonisolated struct HLSSegment: Sendable, Equatable {
    var url: URL
    /// Media sequence number — the implicit AES IV when the key has none.
    var sequence: Int
    var key: HLSKey?
}

nonisolated struct HLSPlaylist: Sendable {
    var playlistURL: URL
    var segments: [HLSSegment]
    var initSegment: URL?
    /// Key in effect when the EXT-X-MAP tag appeared; the init section is
    /// encrypted exactly when such a key applies (RFC 8216 §4.3.2.4/5).
    var initKey: HLSKey?

    /// fMP4 playlists carry an EXT-X-MAP init segment; TS playlists do not.
    var outputExtension: String { initSegment != nil ? "mp4" : "ts" }
}

nonisolated enum HLSLoader {
    static func looksLikePlaylistURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return url.path.lowercased().hasSuffix(".m3u8")
    }

    /// Returns nil when the URL simply is not a playlist (so the caller can
    /// fall back to the ordinary segmented download).
    static func loadPlaylist(_ urlString: String) async throws -> HLSPlaylist? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        guard let (text, finalURL) = try await fetchText(url, session: session) else { return nil }
        var playlistURL = finalURL
        var media = text

        if HLSPlaylistParser.isMaster(text) {
            guard let variant = HLSPlaylistParser.bestVariantURL(in: text, baseURL: finalURL) else {
                throw DownloadError.taskFailed("HLS 主播放列表里没有可用的清晰度")
            }
            guard let (variantText, variantURL) = try await fetchText(variant,
                                                                      session: session) else {
                throw DownloadError.invalidResponse
            }
            playlistURL = variantURL
            media = variantText
        }

        return try HLSPlaylistParser.parseMedia(media, playlistURL: playlistURL)
    }

    /// nil when the body is not an m3u8 document. The final URL is returned
    /// because a CDN redirect changes the base relative segment URLs resolve
    /// against.
    ///
    /// The body is read incrementally and abandoned at the first bytes when it
    /// is not a playlist: this also runs as a fallback for URLs whose server
    /// ignores Range, where `data(for:)` would buffer the whole media file.
    private static func fetchText(_ url: URL,
                                  session: URLSession) async throws -> (String, URL)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DownloadError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DownloadError.httpStatus(http.statusCode)
        }

        let header = Data("#EXTM3U".utf8)
        let limit = 8 * 1024 * 1024
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count == header.count, !data.starts(with: header) {
                return nil
            }
            if data.count > limit {
                return nil
            }
        }
        guard data.starts(with: header),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return (text, http.url ?? url)
    }
}

nonisolated enum HLSPlaylistParser {

    static func isMaster(_ text: String) -> Bool {
        text.contains("#EXT-X-STREAM-INF:")
    }

    static func bestVariantURL(in text: String, baseURL: URL) -> URL? {
        var best: (bandwidth: Int, url: URL)?
        var pendingBandwidth = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                pendingBandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let url = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    if best == nil || pendingBandwidth > best!.bandwidth {
                        best = (pendingBandwidth, url)
                    }
                }
                pendingBandwidth = 0
            }
        }
        return best?.url
    }

    static func parseMedia(_ text: String, playlistURL: URL) throws -> HLSPlaylist {
        guard text.hasPrefix("#EXTM3U") else {
            throw DownloadError.invalidResponse
        }

        var sequence = 0
        var currentKey: HLSKey?
        var initSegment: URL?
        var initKey: HLSKey?
        var segments: [HLSSegment] = []
        var ended = false
        var usesByteRange = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? sequence
            } else if line.hasPrefix("#EXT-X-KEY:") {
                currentKey = try parseKey(String(line.dropFirst("#EXT-X-KEY:".count)),
                                          baseURL: playlistURL)
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"],
                   let url = URL(string: uri, relativeTo: playlistURL)?.absoluteURL {
                    initSegment = url
                    // A KEY tag after the MAP does not apply to the MAP.
                    initKey = currentKey
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                usesByteRange = true
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if line.hasPrefix("#") {
                continue
            } else if let url = URL(string: line, relativeTo: playlistURL)?.absoluteURL {
                segments.append(HLSSegment(url: url, sequence: sequence, key: currentKey))
                sequence += 1
            }
        }

        if usesByteRange {
            throw DownloadError.taskFailed("暂不支持 #EXT-X-BYTERANGE 分片的播放列表")
        }
        if !ended {
            throw DownloadError.taskFailed("暂不支持直播流（播放列表缺少 #EXT-X-ENDLIST）")
        }
        guard !segments.isEmpty else {
            throw DownloadError.taskFailed("播放列表里没有可下载的分片")
        }
        return HLSPlaylist(playlistURL: playlistURL,
                           segments: segments,
                           initSegment: initSegment,
                           initKey: initKey)
    }

    /// `#EXT-X-KEY` attributes: METHOD / URI / IV (quoted or bare).
    private static func parseKey(_ body: String, baseURL: URL) throws -> HLSKey? {
        let attrs = attributes(body)
        let method = (attrs["METHOD"] ?? "NONE").uppercased()
        if method == "NONE" { return nil }
        guard method == "AES-128" else {
            throw DownloadError.taskFailed("暂不支持该 HLS 加密方式：\(method)")
        }
        guard let uriText = attrs["URI"],
              let uri = URL(string: uriText, relativeTo: baseURL)?.absoluteURL else {
            throw DownloadError.taskFailed("HLS 密钥地址无效")
        }
        return HLSKey(method: .aes128, uri: uri, iv: attrs["IV"].flatMap(hexData))
    }

    static func defaultIV(sequence: Int) -> Data {
        var value = UInt64(bitPattern: Int64(sequence)).bigEndian
        var data = Data(repeating: 0, count: 8)
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        return data
    }

    static func hexData(_ text: String) -> Data? {
        var hex = text
        if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    /// Splits `KEY=VALUE,KEY="A,B"` respecting quoted commas.
    private static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var field = ""
        var inQuotes = false
        var fields: [String] = []
        for character in text {
            if character == "\"" {
                inQuotes.toggle()
                field.append(character)
            } else if character == ",", !inQuotes {
                fields.append(field)
                field = ""
            } else {
                field.append(character)
            }
        }
        if !field.isEmpty { fields.append(field) }

        for entry in fields {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<equals]).trimmingCharacters(in: .whitespaces)
            var value = String(entry[entry.index(after: equals)...])
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }
}

nonisolated enum HLSCrypto {
    /// AES-128-CBC with the PKCS#7 padding HLS segments carry.
    static func decryptAES128(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            throw DownloadError.taskFailed("HLS 密钥或 IV 长度不正确")
        }
        let inputCount = data.count
        let keyCount = key.count
        let capacity = inputCount + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var outputLength = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, keyCount,
                                ivBytes.baseAddress,
                                dataBytes.baseAddress, inputCount,
                                outputBytes.baseAddress, capacity,
                                &outputLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw DownloadError.taskFailed("HLS 分片解密失败")
        }
        return output.prefix(outputLength)
    }
}
