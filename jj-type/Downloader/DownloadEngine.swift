//
//  DownloadEngine.swift
//  jj-type
//
//  One segmented download task. The engine probes the link, splits the file
//  into pieces, hands piece numbers to N worker connections, writes every
//  chunk straight to its offset in the preallocated `.part` file and keeps a
//  resume control file (`<uuid>.jjdl`) on disk.
//
//  States: queued → probing → running ⇄ paused → verifying → completed /
//  failed. A failed task keeps its `.part` and control file so 继续 resumes
//  from the completed pieces; a paused task does the same across relaunches.
//

import Darwin
import Foundation

private struct PieceSlot {
    let index: Int
    let start: Int64
    let length: Int64
}

actor DownloadEngine {
    private var record: DownloadRecord
    private var state: DownloadState

    private var control: DownloadControlFile?
    private var pieces: PieceBitfield
    private var pieceSize: Int64
    private var pieceCount: Int

    private var pending: [Int] = []
    private var inFlight: Set<Int> = []
    private var failures: [Int: Int] = [:]

    private var completedPieces: Int
    private var completedBytes: Int64
    private let counter = LockedCounter()

    private var connections: [RangeConnection] = []
    private var workerTasks: [Task<Void, Never>] = []
    private var sink: DownloadSink?
    private var lastControlSave = Date.distantPast

    private var lastSpeedSample: Date?
    private var lastSpeedBytes: Int64 = 0
    private var smoothedSpeed: Double = 0

    // HLS path (in-order commits with a bounded prefetch window, no Range
    // connections).
    private var hlsSegments: [HLSSegment] = []
    private var hlsPlaylistURL: URL?
    private var hlsInitURL: URL?
    private var hlsInitKey: HLSKey?
    private var hlsFileName = ""
    private var hlsCompleted = 0
    private var hlsBytes: Int64 = 0
    private var hlsFD: Int32 = -1
    private var hlsSession: URLSession?
    private var hlsKeyCache: [String: Data] = [:]
    /// Bumped on every HLS start. A loop suspended in a fetch that was
    /// cancelled by a pause must not continue (and fail the task) after the
    /// user resumes; it sees a stale generation and exits silently.
    private var hlsGeneration = 0

    private let directory: URL
    private let partURL: URL
    private let controlURL: URL

    init(record: DownloadRecord) {
        self.record = record
        self.state = record.state
        self.pieces = PieceBitfield(count: max(record.pieceCount, 0))
        self.pieceSize = record.pieceSize
        self.pieceCount = record.pieceCount
        self.completedPieces = record.completedPieces
        self.completedBytes = record.downloadedBytes

        let directory = URL(fileURLWithPath: record.directoryPath, isDirectory: true)
        self.directory = directory
        self.partURL = directory.appendingPathComponent("\(record.id.uuidString).part")
        self.controlURL = directory.appendingPathComponent("\(record.id.uuidString).jjdl")
        self.counter.set(record.downloadedBytes)
    }

    // MARK: - Lifecycle

    func start() async {
        // The state check is the double-start guard: this method runs on the
        // actor with no suspension until it flips the state to `.probing`, and
        // both the Range tree and the HLS loop can be paused at any point
        // (a `starting` flag would outlive the pause and drop the resume).
        switch state {
        case .running, .probing, .verifying, .completed:
            return
        case .queued, .paused, .failed:
            break
        }

        state = .probing
        record.state = .probing
        record.errorText = nil
        resetSpeedSampling()

        do {
            if HLSLoader.looksLikePlaylistURL(record.urlString) {
                try await startHLS()
                return
            }
            let probe = try await DownloadProbe.probe(record.urlString)
            // A pause during the probe leaves the state alone; do not flip a
            // user-requested pause back to running.
            guard state == .probing else { return }
            try prepare(probe: probe)
            if pieceCount > 0 && completedPieces >= pieceCount {
                finishDownload()
                return
            }
            state = .running
            record.state = .running
            spawnWorkers()
            maybeSaveControl(force: true)
        } catch {
            // A server without Range support may still be an HLS playlist
            // served from an extension-less URL — try that once before
            // failing. A genuine playlist error (e.g. a live stream) is
            // reported as-is instead of the generic Range message.
            if case DownloadError.rangeUnsupported = error {
                do {
                    try await startHLS()
                } catch let hlsError {
                    fail(hlsError)
                }
                return
            }
            fail(error)
        }
    }

    func pause() {
        guard state == .running || state == .probing else { return }
        state = .paused
        record.state = .paused
        stopWorkers(requeue: true)
        // Cancel the in-flight HLS segment fetch; the loop commits only whole
        // segments, so the partial response is simply discarded.
        hlsSession?.invalidateAndCancel()
        hlsSession = nil
        closeHLSFile()
        // stopWorkers() resets the counter to the Range-path total, which is 0
        // for an HLS task; the committed segment bytes are the truth there.
        if !hlsSegments.isEmpty { counter.set(hlsBytes) }
        DownloadRateLimiter.shared.resetSchedule()
        resetSpeedSampling()
        maybeSaveControl(force: true)
    }

    /// Removes the task's temporary files. A completed download keeps its
    /// final file; only the bookkeeping is dropped by the manager.
    func deleteFiles() {
        stopWorkers(requeue: false)
        hlsSession?.invalidateAndCancel()
        hlsSession = nil
        closeHLSFile()
        pending.removeAll()
        sink?.close()
        sink = nil
        control = nil
        DownloadRateLimiter.shared.resetSchedule()
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: controlURL)
        state = .paused
        record.state = .paused
    }

    // MARK: - Preparation

    private func prepare(probe: DownloadProbeResult) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if control == nil {
            control = DownloadFiles.loadControl(from: controlURL)
        }

        if let existing = control,
           existing.urlString == record.urlString,
           existing.pieces.count > 0 {
            var valid = probe.supportsRanges
                && existing.totalBytes == probe.totalBytes
                && existing.pieces.isValid
            if valid {
                let attributes = try? FileManager.default.attributesOfItem(atPath: partURL.path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
                valid = size == existing.totalBytes
            }
            if valid, let old = existing.etag, let new = probe.etag, old != new {
                valid = false
            }
            if valid, let old = existing.lastModified, let new = probe.lastModified, old != new {
                valid = false
            }

            if valid {
                pieceSize = existing.pieceSize
                pieceCount = existing.pieces.count
                pieces = existing.pieces
                completedPieces = pieces.completedCount
                completedBytes = DownloadFiles.completedBytes(pieces: pieces,
                                                              pieceSize: pieceSize,
                                                              totalBytes: existing.totalBytes)
                record.fileName = existing.fileName
                record.totalBytes = existing.totalBytes
                record.pieceSize = pieceSize
                record.pieceCount = pieceCount
                record.completedPieces = completedPieces
                record.downloadedBytes = completedBytes
                sink?.close()
                sink = try DownloadSink(resumeAt: partURL, totalBytes: existing.totalBytes)
                counter.set(completedBytes)
                rebuildPending()
                return
            }

            // Validators or size changed: the old bytes cannot be trusted.
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: controlURL)
            control = nil
            sink?.close()
            sink = nil
        }

        guard probe.supportsRanges else {
            throw DownloadError.rangeUnsupported
        }

        let total = probe.totalBytes
        let connectionCount = max(1, min(record.connections, 8))
        pieceSize = DownloadFiles.pieceSize(totalBytes: total, connections: connectionCount)
        pieceCount = max(1, Int((total + pieceSize - 1) / pieceSize))
        pieces = PieceBitfield(count: pieceCount)
        completedPieces = 0
        completedBytes = 0
        record.fileName = DownloadFiles.uniqueFileName(probe.fileName, in: directory)
        record.totalBytes = total
        record.pieceSize = pieceSize
        record.pieceCount = pieceCount
        record.completedPieces = 0
        record.downloadedBytes = 0
        sink = try DownloadSink(createAt: partURL, totalBytes: total)
        counter.set(0)

        let fresh = DownloadControlFile(version: 1,
                                        urlString: record.urlString,
                                        totalBytes: total,
                                        pieceSize: pieceSize,
                                        pieces: pieces,
                                        etag: probe.etag,
                                        lastModified: probe.lastModified,
                                        fileName: record.fileName,
                                        updatedAt: Date())
        control = fresh
        try DownloadFiles.saveControl(fresh, to: controlURL)
        rebuildPending()
    }

    private func rebuildPending() {
        pending = (0..<pieceCount).filter { !pieces.isComplete($0) }
        inFlight.removeAll()
        failures.removeAll()
    }

    // MARK: - Workers

    private func spawnWorkers() {
        guard let sink else { return }
        let count = max(1, min(record.connections, 8))
        for _ in 0..<count {
            let connection = RangeConnection(sink: sink, counter: counter)
            connections.append(connection)
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runWorker(connection)
            }
            workerTasks.append(task)
        }
    }

    private func runWorker(_ connection: RangeConnection) async {
        while true {
            if Task.isCancelled { break }
            guard state == .running, let piece = claimNextPiece() else { break }
            do {
                let request = makeRangeRequest(piece)
                try await connection.download(request: request,
                                              start: piece.start,
                                              length: piece.length)
                finishPiece(piece)
            } catch is CancellationError {
                requeue(piece)
                break
            } catch let urlError as URLError where urlError.code == .cancelled {
                requeue(piece)
                break
            } catch {
                if handleFailure(piece, error: error) {
                    break
                }
                let attempts = failures[piece.index] ?? 1
                let delay = min(8.0, pow(2.0, Double(attempts - 1)) * 0.5)
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
        }
    }

    private func claimNextPiece() -> PieceSlot? {
        guard !pending.isEmpty else { return nil }
        let index = pending.removeFirst()
        inFlight.insert(index)
        let start = Int64(index) * pieceSize
        let length = DownloadFiles.pieceLength(index: index,
                                               pieceSize: pieceSize,
                                               totalBytes: record.totalBytes)
        return PieceSlot(index: index, start: start, length: length)
    }

    private func makeRangeRequest(_ piece: PieceSlot) -> URLRequest {
        let url = URL(string: record.urlString) ?? URL(string: "https://invalid.local")!
        var request = URLRequest(url: url)
        request.setValue("bytes=\(piece.start)-\(piece.start + piece.length - 1)",
                         forHTTPHeaderField: "Range")
        // A compressed body would break byte offsets; never negotiate gzip.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private func finishPiece(_ piece: PieceSlot) {
        guard inFlight.remove(piece.index) != nil else { return }
        guard state == .running, !pieces.isComplete(piece.index) else { return }
        pieces.setComplete(piece.index)
        completedPieces += 1
        completedBytes += piece.length
        counter.set(completedBytes)
        record.downloadedBytes = completedBytes
        record.completedPieces = completedPieces
        maybeSaveControl()
        if completedPieces >= pieceCount {
            finishDownload()
        }
    }

    private func requeue(_ piece: PieceSlot) {
        guard inFlight.remove(piece.index) != nil else { return }
        guard !pieces.isComplete(piece.index) else { return }
        pending.append(piece.index)
        pending.sort()
    }

    /// Returns true when the task must stop (fatal error or retry exhaustion).
    private func handleFailure(_ piece: PieceSlot, error: Error) -> Bool {
        if let downloadError = error as? DownloadError, downloadError.isFatal {
            fail(downloadError)
            return true
        }
        inFlight.remove(piece.index)
        let attempts = (failures[piece.index] ?? 0) + 1
        failures[piece.index] = attempts
        if attempts >= 5 || state != .running {
            fail(DownloadError.taskFailed("多次重试仍失败：\(error.localizedDescription)"))
            return true
        }
        if !pieces.isComplete(piece.index) {
            pending.append(piece.index)
            pending.sort()
        }
        return false
    }

    private func stopWorkers(requeue: Bool) {
        for task in workerTasks {
            task.cancel()
        }
        workerTasks.removeAll()
        for connection in connections {
            connection.close()
        }
        connections.removeAll()
        if requeue {
            for index in inFlight {
                if !pieces.isComplete(index) {
                    pending.append(index)
                }
            }
            pending.sort()
            counter.set(completedBytes)
        }
        inFlight.removeAll()
    }

    // MARK: - Completion

    private func finishDownload() {
        state = .verifying
        record.state = .verifying
        stopWorkers(requeue: false)
        sink?.close()
        sink = nil

        do {
            guard let control else { throw DownloadError.incompleteData }
            let attributes = try FileManager.default.attributesOfItem(atPath: partURL.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            guard size == control.totalBytes else { throw DownloadError.incompleteData }

            var destination = directory.appendingPathComponent(control.fileName)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = DownloadFiles.uniqueFileURL(in: directory, fileName: control.fileName)
            }
            try FileManager.default.moveItem(at: partURL, to: destination)
            try? FileManager.default.removeItem(at: controlURL)

            record.fileName = destination.lastPathComponent
            record.downloadedBytes = control.totalBytes
            record.completedPieces = pieceCount
            record.state = .completed
            record.errorText = nil
            state = .completed
            self.control = nil
            resetSpeedSampling()
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        // A user-requested pause wins over a late worker failure: never let
        // the dying connection flip a deleted or paused task back to failed
        // (which could re-create the control file after deletion).
        guard state != .completed, state != .paused else { return }
        state = .failed
        record.state = .failed
        record.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        stopWorkers(requeue: false)
        hlsSession?.invalidateAndCancel()
        hlsSession = nil
        closeHLSFile()
        if !hlsSegments.isEmpty { counter.set(hlsBytes) }
        sink?.close()
        sink = nil
        resetSpeedSampling()
        maybeSaveControl(force: true)
    }

    // MARK: - HLS

    private func startHLS() async throws {
        guard let playlist = try await HLSLoader.loadPlaylist(record.urlString) else {
            if HLSLoader.looksLikePlaylistURL(record.urlString) {
                throw DownloadError.taskFailed("链接不是有效的 HLS 播放列表")
            }
            throw DownloadError.rangeUnsupported
        }
        guard state == .probing else { return }
        try prepareHLS(playlist)
        hlsGeneration += 1
        let generation = hlsGeneration
        state = .running
        record.state = .running
        await runHLSLoop(generation: generation)
    }

    /// Resumes from the control file when the playlist is unchanged and the
    /// part file still covers the committed bytes; otherwise restarts.
    private func prepareHLS(_ playlist: HLSPlaylist) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if control == nil {
            control = DownloadFiles.loadControl(from: controlURL)
        }

        if let existing = control,
           let resume = existing.hls,
           existing.urlString == record.urlString,
           resume.playlistURL == playlist.playlistURL.absoluteString,
           resume.segments == playlist.segments.map({ $0.url.absoluteString }),
           resume.completedSegments >= 0,
           resume.completedSegments <= playlist.segments.count,
           FileManager.default.fileExists(atPath: partURL.path) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: partURL.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
            if size >= resume.committedBytes {
                hlsSegments = playlist.segments
                hlsPlaylistURL = playlist.playlistURL
                hlsInitURL = playlist.initSegment
                hlsInitKey = playlist.initKey
                hlsCompleted = resume.completedSegments
                hlsBytes = resume.committedBytes
                hlsFileName = resume.fileName
                pieceCount = playlist.segments.count
                completedPieces = hlsCompleted
                pieces = PieceBitfield(count: pieceCount)
                for index in 0..<hlsCompleted { pieces.setComplete(index) }
                record.fileName = hlsFileName
                record.totalBytes = 0
                record.pieceSize = 0
                record.pieceCount = pieceCount
                record.completedPieces = hlsCompleted
                record.downloadedBytes = hlsBytes
                try openHLSFile(truncateTo: hlsBytes)
                counter.set(hlsBytes)
                return
            }
        }

        // Fresh run: validators or the playlist changed, old bytes are unusable.
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: controlURL)
        control = nil
        hlsSegments = playlist.segments
        hlsPlaylistURL = playlist.playlistURL
        hlsInitURL = playlist.initSegment
        hlsInitKey = playlist.initKey
        hlsCompleted = 0
        hlsBytes = 0
        hlsKeyCache.removeAll()
        pieceCount = playlist.segments.count
        pieces = PieceBitfield(count: pieceCount)
        completedPieces = 0
        let base = DownloadFiles.sanitizedName(
            playlist.playlistURL.deletingPathExtension().lastPathComponent,
            fallback: "download")
        hlsFileName = "\(base).\(playlist.outputExtension)"
        record.fileName = hlsFileName
        record.totalBytes = 0
        record.pieceSize = 0
        record.pieceCount = pieceCount
        record.completedPieces = 0
        record.downloadedBytes = 0
        try openHLSFile(truncateTo: 0)
        counter.set(0)

        let fresh = DownloadControlFile(
            version: 2,
            urlString: record.urlString,
            totalBytes: 0,
            pieceSize: 0,
            pieces: pieces,
            etag: nil,
            lastModified: nil,
            fileName: hlsFileName,
            updatedAt: Date(),
            hls: HLSResumeState(playlistURL: playlist.playlistURL.absoluteString,
                                segments: playlist.segments.map { $0.url.absoluteString },
                                completedSegments: 0,
                                committedBytes: 0,
                                fileName: hlsFileName))
        control = fresh
        try DownloadFiles.saveControl(fresh, to: controlURL)
    }

    private func runHLSLoop(generation: Int) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The system default of 6 per host would silently cap a 7–8 segment
        // prefetch window on HTTP/1.1 servers.
        configuration.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: configuration)
        hlsSession = session
        defer {
            session.invalidateAndCancel()
            if hlsSession === session { hlsSession = nil }
        }

        func isCurrent() -> Bool { state == .running && generation == hlsGeneration }

        if hlsBytes == 0, let initURL = hlsInitURL {
            do {
                let raw = try await fetch(initURL, session: session)
                guard isCurrent() else { return }
                // An encrypted playlist encrypts the EXT-X-MAP init section
                // with the key in effect when the tag appeared (its IV is
                // required by the spec).
                let data: Data
                if let key = hlsInitKey {
                    data = try await decrypt(data: raw, key: key,
                                             sequence: hlsSegments.first?.sequence ?? 0,
                                             session: session)
                } else {
                    data = raw
                }
                guard isCurrent() else { return }
                let added = try appendHLS(data)
                commitHLSControl()
                await paceHLS(bytes: added, generation: generation)
            } catch {
                guard isCurrent() else { return }
                fail(DownloadError.taskFailed(
                    "HLS 初始化分片下载失败：\(error.localizedDescription)"))
                return
            }
        }

        // Bounded prefetch: HLS segments are independent requests, so the same
        // "单任务连接数" setting that parallelizes Range downloads is used as
        // the prefetch window here. Segments are still appended strictly in
        // playlist order; at most `window` fetched segments are held in memory.
        let requested = record.connections
        let window = requested >= 1 ? min(requested, 8) : DownloadSettings.connections
        var prefetches: [Int: Task<Data, Error>] = [:]
        var nextFetch = hlsCompleted
        defer {
            for task in prefetches.values { task.cancel() }
        }

        func fillPrefetchWindow() {
            while prefetches.count < window, nextFetch < hlsSegments.count {
                let index = nextFetch
                let segment = hlsSegments[index]
                prefetches[index] = Task {
                    try await self.fetchSegmentPaced(segment,
                                                     session: session,
                                                     generation: generation)
                }
                nextFetch += 1
            }
        }

        while hlsCompleted < hlsSegments.count {
            guard isCurrent() else { return }
            fillPrefetchWindow()
            guard let commitTask = prefetches[hlsCompleted] else { return }
            let data: Data
            do {
                data = try await commitTask.value
            } catch {
                prefetches[hlsCompleted] = nil
                guard isCurrent() else { return }
                fail(DownloadError.taskFailed(
                    "HLS 分片下载失败：\(error.localizedDescription)"))
                return
            }
            prefetches[hlsCompleted] = nil
            guard isCurrent() else { return }

            do {
                try appendHLS(data)
            } catch {
                fail(error)
                return
            }

            pieces.setComplete(hlsCompleted)
            hlsCompleted += 1
            completedPieces = hlsCompleted
            record.completedPieces = hlsCompleted
            record.downloadedBytes = hlsBytes
            counter.set(hlsBytes)
            commitHLSControl()
            // Pacing happens at fetch time (fetchSegmentPaced); the burst that
            // can outrun the cap is bounded by the window because those slots
            // hold their data until the in-order commit catches up.
        }

        if isCurrent() { finishHLS() }
    }

    /// One prefetched segment: network fetch, decrypt, retries and rate-limit
    /// pacing. Runs concurrently with the other window slots.
    private func fetchSegmentPaced(_ segment: HLSSegment,
                                   session: URLSession,
                                   generation: Int) async throws -> Data {
        var attempt = 0
        while true {
            guard state == .running, generation == hlsGeneration else {
                throw CancellationError()
            }
            do {
                let data = try await fetchSegment(segment, session: session)
                guard state == .running, generation == hlsGeneration else {
                    throw CancellationError()
                }
                await paceHLS(bytes: data.count, generation: generation)
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard state == .running, generation == hlsGeneration else {
                    throw CancellationError()
                }
                attempt += 1
                if attempt >= 3 { throw error }
                let delay = pow(2.0, Double(attempt - 1)) * 0.5
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
        }
    }

    private func fetchSegment(_ segment: HLSSegment, session: URLSession) async throws -> Data {
        let raw = try await fetch(segment.url, session: session)
        guard let key = segment.key else { return raw }
        return try await decrypt(data: raw, key: key, sequence: segment.sequence, session: session)
    }

    private func decrypt(data: Data, key: HLSKey, sequence: Int,
                         session: URLSession) async throws -> Data {
        guard key.method == .aes128 else { return data }
        guard let keyURL = key.uri else {
            throw DownloadError.taskFailed("HLS 密钥地址缺失")
        }
        let keyData: Data
        if let cached = hlsKeyCache[keyURL.absoluteString] {
            keyData = cached
        } else {
            let fetched = try await fetch(keyURL, session: session)
            hlsKeyCache[keyURL.absoluteString] = fetched
            keyData = fetched
        }
        let iv = key.iv ?? HLSPlaylistParser.defaultIV(sequence: sequence)
        return try HLSCrypto.decryptAES128(data, key: keyData, iv: iv)
    }

    private func fetch(_ url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw DownloadError.httpStatus(http.statusCode)
        }
        return data
    }

    /// HLS sleeps asynchronously (never blocking the actor); 0.5 s slices keep
    /// a pause responsive even under a very low cap.
    private func paceHLS(bytes: Int, generation: Int) async {
        var remaining = DownloadRateLimiter.shared.consume(bytes, maxSleep: 60)
        while remaining > 0, state == .running, generation == hlsGeneration {
            let slice = min(remaining, 0.5)
            try? await Task.sleep(for: .seconds(slice))
            remaining -= slice
        }
    }

    private func commitHLSControl() {
        guard var control, let playlistURL = hlsPlaylistURL else { return }
        control.pieces = pieces
        control.fileName = hlsFileName
        control.hls = HLSResumeState(playlistURL: playlistURL.absoluteString,
                                     segments: hlsSegments.map { $0.url.absoluteString },
                                     completedSegments: hlsCompleted,
                                     committedBytes: hlsBytes,
                                     fileName: hlsFileName)
        control.updatedAt = Date()
        self.control = control
        lastControlSave = Date()
        try? DownloadFiles.saveControl(control, to: controlURL)
    }

    private func finishHLS() {
        state = .verifying
        record.state = .verifying
        closeHLSFile()

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: partURL.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            guard size > 0, size == hlsBytes else { throw DownloadError.incompleteData }

            var destination = directory.appendingPathComponent(hlsFileName)
            if FileManager.default.fileExists(atPath: destination.path) {
                destination = DownloadFiles.uniqueFileURL(in: directory, fileName: hlsFileName)
            }
            try FileManager.default.moveItem(at: partURL, to: destination)
            try? FileManager.default.removeItem(at: controlURL)

            record.fileName = destination.lastPathComponent
            record.totalBytes = size
            record.downloadedBytes = size
            record.completedPieces = pieceCount
            record.state = .completed
            record.errorText = nil
            state = .completed
            control = nil
            resetSpeedSampling()
        } catch {
            fail(error)
        }
    }

    private func openHLSFile(truncateTo offset: Int64) throws {
        closeHLSFile()
        let fd = open(partURL.path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else {
            throw DownloadError.fileSystem(
                "无法创建临时文件：\(String(cString: strerror(errno)))")
        }
        if ftruncate(fd, off_t(offset)) != 0 {
            Darwin.close(fd)
            throw DownloadError.fileSystem("无法准备临时文件")
        }
        hlsFD = fd
    }

    private func closeHLSFile() {
        guard hlsFD >= 0 else { return }
        Darwin.close(hlsFD)
        hlsFD = -1
    }

    @discardableResult
    private func appendHLS(_ data: Data) throws -> Int {
        guard !data.isEmpty else { return 0 }
        guard hlsFD >= 0 else { throw DownloadError.fileSystem("临时文件已关闭") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = pwrite(hlsFD,
                                    base.advanced(by: written),
                                    raw.count - written,
                                    off_t(hlsBytes) + off_t(written))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw DownloadError.fileSystem(
                        "写入失败：\(String(cString: strerror(errno)))")
                }
                written += result
            }
        }
        hlsBytes += Int64(data.count)
        return data.count
    }

    // MARK: - Persistence

    private func maybeSaveControl(force: Bool = false) {
        guard var control else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastControlSave) < 1.0 {
            return
        }
        lastControlSave = now
        control.pieces = pieces
        control.fileName = record.fileName
        control.updatedAt = now
        self.control = control
        try? DownloadFiles.saveControl(control, to: controlURL)
    }

    // MARK: - Snapshots

    func snapshot() -> DownloadSnapshot {
        updateSpeed()
        return DownloadSnapshot(id: record.id,
                                fileName: record.fileName,
                                directoryPath: record.directoryPath,
                                state: state,
                                totalBytes: record.totalBytes,
                                downloadedBytes: state == .completed ? record.totalBytes : counter.current,
                                bytesPerSecond: smoothedSpeed,
                                connections: connections.count,
                                completedPieces: completedPieces,
                                pieceCount: pieceCount,
                                errorText: record.errorText)
    }

    func currentRecord() -> DownloadRecord {
        var current = record
        current.state = state
        current.downloadedBytes = state == .completed ? current.totalBytes : counter.current
        current.completedPieces = completedPieces
        current.pieceCount = pieceCount
        return current
    }

    private func updateSpeed() {
        let now = Date()
        let bytes = counter.current
        guard state == .running else {
            smoothedSpeed = 0
            return
        }
        guard let last = lastSpeedSample else {
            lastSpeedSample = now
            lastSpeedBytes = bytes
            return
        }
        let interval = now.timeIntervalSince(last)
        guard interval >= 0.2 else { return }
        let instant = Double(bytes - lastSpeedBytes) / interval
        smoothedSpeed = smoothedSpeed == 0 ? instant : smoothedSpeed * 0.65 + instant * 0.35
        lastSpeedSample = now
        lastSpeedBytes = bytes
    }

    private func resetSpeedSampling() {
        lastSpeedSample = nil
        lastSpeedBytes = counter.current
        smoothedSpeed = 0
    }
}
