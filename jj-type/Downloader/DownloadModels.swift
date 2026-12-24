//
//  DownloadModels.swift
//  jj-type
//
//  Value types shared by the download engine and its UI: task state, the
//  persisted task record, the piece bitfield, the resume control file and
//  user-facing errors.
//

import Foundation

nonisolated enum DownloadState: String, Codable, Sendable {
    case queued
    case probing
    case running
    case paused
    case verifying
    case completed
    case failed
}

/// One row of the persisted task list (`tasks.json`). The engine keeps this
/// up to date; the manager persists it. The control file `.jjdl` remains the
/// authoritative resume source (it holds the completed-piece bitfield).
nonisolated struct DownloadRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var urlString: String
    var fileName: String
    var directoryPath: String
    var totalBytes: Int64
    var downloadedBytes: Int64
    var connections: Int
    var pieceSize: Int64
    var pieceCount: Int
    var completedPieces: Int
    var state: DownloadState
    var errorText: String?
    var createdAt: Date
}

/// Immutable per-tick view consumed by the window (speed/progress).
nonisolated struct DownloadSnapshot: Equatable, Sendable {
    var id: UUID
    var fileName: String
    var directoryPath: String
    var state: DownloadState
    var totalBytes: Int64
    var downloadedBytes: Int64
    var bytesPerSecond: Double
    var connections: Int
    var completedPieces: Int
    var pieceCount: Int
    var errorText: String?
}

/// Compact bitfield of finished pieces. Codable (Data is base64 in JSON), so
/// the control file stays small even for tens of thousands of pieces.
nonisolated struct PieceBitfield: Codable, Equatable, Sendable {
    private(set) var count: Int
    private var bits: Data

    init(count: Int) {
        let clamped = max(0, count)
        self.count = clamped
        self.bits = Data(repeating: 0, count: (clamped + 7) / 8)
    }

    var isValid: Bool {
        bits.count == (count + 7) / 8
    }

    func isComplete(_ index: Int) -> Bool {
        let byteIndex = index / 8
        guard index >= 0, index < count, byteIndex < bits.count else { return false }
        return (bits[byteIndex] & UInt8(1 << (index % 8))) != 0
    }

    mutating func setComplete(_ index: Int) {
        let byteIndex = index / 8
        guard index >= 0, index < count, byteIndex < bits.count else { return }
        bits[byteIndex] |= UInt8(1 << (index % 8))
    }

    var completedCount: Int {
        var total = 0
        for byte in bits {
            total += byte.nonzeroBitCount
        }
        return min(total, count)
    }
}

/// HLS progress. Segments are downloaded strictly in order, so the resume
/// point is a completed prefix plus the exact byte count already committed to
/// the part file (a crash mid-append is truncated back to it).
nonisolated struct HLSResumeState: Codable, Sendable {
    var playlistURL: String
    var segments: [String]
    var completedSegments: Int
    var committedBytes: Int64
    var fileName: String
}

/// Resume control file (`<uuid>.jjdl`). Written atomically after completed
/// pieces (coalesced to at most once per second) so a kill -9 loses at most
/// the last second of completed pieces — the bytes on disk are still valid,
/// the affected pieces are simply downloaded again.
nonisolated struct DownloadControlFile: Codable, Sendable {
    var version: Int
    var urlString: String
    var totalBytes: Int64
    var pieceSize: Int64
    var pieces: PieceBitfield
    var etag: String?
    var lastModified: String?
    var fileName: String
    var updatedAt: Date
    var hls: HLSResumeState? = nil
}

nonisolated struct DownloadProbeResult: Sendable {
    var url: URL
    var totalBytes: Int64
    var supportsRanges: Bool
    var etag: String?
    var lastModified: String?
    var fileName: String
}

nonisolated enum DownloadError: LocalizedError, Sendable {
    case invalidURL
    case missingLength
    case loginRequired
    case notAFile
    case rangeUnsupported
    case invalidResponse
    case httpStatus(Int)
    case incompleteData
    case fileSystem(String)
    case taskFailed(String)
    case duplicate(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "链接无效，只支持 http/https"
        case .missingLength:
            return "服务器未提供文件大小，暂不支持该链接"
        case .loginRequired:
            return "该链接需要登录后才能下载（已跳转到登录 / 未授权页面），请登录后在浏览器中下载，或使用无需登录的直链"
        case .notAFile:
            return "该链接返回的是网页而不是文件，可能需要登录或链接已失效"
        case .rangeUnsupported:
            return "服务器不支持分段下载，无法加速或续传"
        case .invalidResponse:
            return "服务器响应异常"
        case .httpStatus(let code):
            return "服务器返回 HTTP \(code)"
        case .incompleteData:
            return "数据不完整"
        case .fileSystem(let message):
            return message
        case .taskFailed(let message):
            return message
        case .duplicate(let message):
            return message
        }
    }

    /// Fatal errors end the task immediately; everything else is retried.
    var isFatal: Bool {
        switch self {
        case .invalidURL, .missingLength, .loginRequired, .notAFile, .rangeUnsupported, .duplicate:
            return true
        case .httpStatus(let code):
            return [400, 401, 403, 404, 410, 416].contains(code)
        case .invalidResponse, .incompleteData, .fileSystem, .taskFailed:
            return false
        }
    }
}
