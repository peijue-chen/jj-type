//
//  RangeConnection.swift
//  jj-type
//
//  One persistent HTTP connection used by a download worker. Each worker owns
//  its own URLSession (and therefore its own TCP connection): multiplexing
//  every Range request onto one HTTP/2 connection would share a single
//  congestion window and defeat the whole point of segmented downloads.
//

import Foundation

nonisolated final class RangeConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let sink: DownloadSink
    private let counter: LockedCounter
    private let lock = NSLock()

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var startOffset: Int64 = 0
    private var expectedLength: Int64 = 0
    private var received: Int64 = 0
    private var finished = false
    private var cancelled = false
    private var failure: Error?

    init(sink: DownloadSink, counter: LockedCounter) {
        self.sink = sink
        self.counter = counter
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7200
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// Downloads exactly `length` bytes starting at `start`. The request must
    /// already carry the matching Range header; the 206 response is verified.
    func download(request: URLRequest, start: Int64, length: Int64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            guard let session else {
                lock.unlock()
                continuation.resume(throwing: DownloadError.fileSystem("连接已关闭"))
                return
            }
            self.continuation = continuation
            startOffset = start
            expectedLength = length
            received = 0
            finished = false
            cancelled = false
            failure = nil
            let task = session.dataTask(with: request)
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    /// Tears the connection down for good (pause / failure / completion).
    func close() {
        lock.lock()
        cancelled = true
        let task = self.task
        self.task = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(DownloadError.invalidResponse))
            return
        }
        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            if http.statusCode == 200 {
                finish(.failure(DownloadError.rangeUnsupported))
            } else {
                finish(.failure(DownloadError.httpStatus(http.statusCode)))
            }
            return
        }
        if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let start = DownloadFiles.contentRangeStart(contentRange),
           start != startOffset {
            completionHandler(.cancel)
            finish(.failure(DownloadError.invalidResponse))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.lock()
        if cancelled || finished {
            lock.unlock()
            return
        }
        // Validate the chunk against the piece BEFORE writing: an overlong
        // response used to be pwritten past the piece boundary, extending the
        // preallocated .part file and breaking the size check on resume.
        if received + Int64(data.count) > expectedLength {
            if failure == nil { failure = DownloadError.invalidResponse }
            lock.unlock()
            dataTask.cancel()
            return
        }
        let offset = startOffset + received
        lock.unlock()

        do {
            try sink.write(data, at: offset)
        } catch {
            lock.lock()
            if failure == nil { failure = error }
            lock.unlock()
            dataTask.cancel()
            return
        }

        lock.lock()
        if cancelled || finished {
            lock.unlock()
            return
        }
        received += Int64(data.count)
        lock.unlock()
        counter.add(Int64(data.count))

        // Global speed cap: sleeping on this connection's own delegate queue
        // backpressures its socket without holding up other workers. The wait
        // is paid in short slices (the full wait can be many seconds at a low
        // cap and with large chunks) so pause/close stays responsive. Sleeping
        // once per chunk under a capped wait let 4 connections share nothing —
        // each sustained chunk/maxSleep and the limit was simply overrun.
        var remaining = DownloadRateLimiter.shared.consume(data.count, maxSleep: 30)
        while remaining > 0 {
            lock.lock()
            let stop = cancelled || finished
            lock.unlock()
            if stop { break }
            let slice = min(remaining, 0.2)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let failure = self.failure
        let wasCancelled = cancelled
        let receivedCount = received
        let expected = expectedLength
        lock.unlock()

        if let failure {
            finish(.failure(failure))
            return
        }
        if wasCancelled {
            finish(.failure(CancellationError()))
            return
        }
        if let error {
            if (error as? URLError)?.code == .cancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        if receivedCount != expected {
            finish(.failure(DownloadError.incompleteData))
            return
        }
        finish(.success(()))
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        lock.unlock()

        switch result {
        case .success:
            continuation?.resume()
        case .failure(let error):
            continuation?.resume(throwing: error)
        }
    }
}
