import Foundation
import AVFoundation

enum ProgressivePolicy {
    static func bytesPerSecond(bitRateKbps: Int) -> Double { Double([64,96,128,160,192,256,320].contains(bitRateKbps) ? bitRateKbps : 128) * 125 }
    static func preRollBytes(expectedDuration: Double, bitRateKbps: Int) -> Int64 {
        let seconds = min(12, max(4, expectedDuration.isFinite && expectedDuration > 0 ? expectedDuration : 12))
        return Int64(min(max(seconds * bytesPerSecond(bitRateKbps: bitRateKbps), 65_536), 4_194_304))
    }
    /// Never let a next-song transfer compete with an unfinished current song.
    static let preloadLead: Double = 30
    static let resumeBufferSeconds: Double = 8
    static func canResume(bufferedAhead: Double, remaining: Double, complete: Bool) -> Bool {
        guard bufferedAhead.isFinite, bufferedAhead > 0 else { return false }
        return bufferedAhead >= resumeBufferSeconds || (complete && remaining.isFinite && remaining > 0 && bufferedAhead >= max(0.05, remaining - 0.15))
    }
    static func canPreload(currentComplete: Bool, remaining: Double) -> Bool {
        currentComplete && remaining.isFinite && remaining > 0 && remaining <= preloadLead
    }
    static func isNaturalEnd(complete: Bool, actual: Double, duration: Double) -> Bool {
        complete && actual.isFinite && duration.isFinite && duration > 0 && actual >= duration - 2
    }
}

/// Mutations, URLSession callbacks and the watchdog share one serial queue.
/// A local HTTP reader waits at the current write head without reporting EOF.
/// File length is authoritative only after HTTP completion and validation.
final class ProgressiveSongBuffer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let fileLimit: Int64 = 64 * 1024 * 1024
    let fileURL: URL
    let streamURL: URL
    let expectedDuration: Double
    let preRollBytes: Int64
    private let work = DispatchQueue(label: "app.cloudmusic.progressive.download")
    private let server: GrowingAudioServer
    let streamingSource: CMGrowingAudioSource
    private let idleTimeout: Double
    private let totalTimeout: Double
    private let skipValidation: Bool
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var watchdogTimedOutTask: Int?
    private var timer: DispatchSourceTimer?
    private var file: FileHandle?
    private var initialError: Error?
    private var started = false
    private var terminal = false
    private var cancelled = false
    private var preRollFired = false
    private var bytes: Int64 = 0
    private var length: Int64?
    private var mime = "audio/mpeg"
    private var validator: String?
    private var replayOffset: Int64 = 0
    private var resumingRange = false
    private var resumeStart: Int64 = 0
    private var retries = 0
    private var reconnects = 0
    private var requestStartBytes: Int64 = 0
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var lastUsefulProgress = ProcessInfo.processInfo.systemUptime
    private var requestBytes: Int64 = 0
    private var usefulRequestBytes: Int64 = 0
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var lastReport: Int64 = 0
    private var lastSpaceCheck: Int64 = -1
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var result: PreparedSong?
    private var error: Error?
    private let bufferID = UUID().uuidString
    private var onComplete: ((PreparedSong) -> Void)?
    private var onFail: ((Error) -> Void)?
    /// Also delivers a preloaded song that finished before it was promoted.
    func observe(complete: @escaping (PreparedSong) -> Void, failed: @escaping (Error) -> Void) {
        work.async {
            self.onComplete = complete; self.onFail = failed
            if let result = self.result { complete(result) }
            else if let error = self.error { failed(error) }
        }
    }
    var completedSong: PreparedSong? { work.sync { result } }
    var failure: Error? { work.sync { error } }
    var isFinished: Bool { work.sync { terminal } }
    var progress: (bytes: Int64, idle: Double) { work.sync { (bytes, ProcessInfo.processInfo.systemUptime-lastProgress) } }
    var usefulIdle: Double { work.sync { ProcessInfo.processInfo.systemUptime-lastUsefulProgress } }

    init(url: URL, expectedDuration: Double, bitRateKbps: Int, directory: URL? = nil,
         idleTimeout: Double = 90, totalTimeout: Double = 1800, skipValidation: Bool = false) {
        self.streamURL = url; self.expectedDuration = expectedDuration
        self.idleTimeout = idleTimeout; self.totalTimeout = totalTimeout; self.skipValidation = skipValidation
        preRollBytes = ProgressivePolicy.preRollBytes(expectedDuration: expectedDuration, bitRateKbps: bitRateKbps)
        let root = directory ?? SongBuffer.shared.root
        fileURL = root.appendingPathComponent(UUID().uuidString + ".mp3")
        server = GrowingAudioServer(fileURL: fileURL)
        streamingSource = CMGrowingAudioSource(fileURL:fileURL,duration:expectedDuration)
        super.init()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            file = try FileHandle(forWritingTo: fileURL)
        } catch { initialError = error }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = idleTimeout; configuration.timeoutIntervalForResource = totalTimeout
        configuration.waitsForConnectivity = true
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.httpMaximumConnectionsPerHost = 1
        let delegateQueue = OperationQueue(); delegateQueue.maxConcurrentOperationCount = 1; delegateQueue.underlyingQueue = work
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }
    deinit { timer?.cancel(); server.stop(); try? file?.close(); try? FileManager.default.removeItem(at: fileURL) }
    func start() { work.async { self.begin() } }
    private func begin() {
        guard !started, !terminal else { return }; started = true
        if let initialError { fail(initialError); return }
        startedAt = ProcessInfo.processInfo.systemUptime; lastProgress = startedAt
        PlaybackDiagnostics.shared.record("progressive_download_started", ["buffer_id": bufferID, "expected_duration": expectedDuration, "pre_roll_bytes": preRollBytes])
        requestDownload()
        let timer = DispatchSource.makeTimerSource(queue: work); self.timer = timer
        timer.schedule(deadline: .now() + min(1, idleTimeout/4), repeating: min(1, idleTimeout/4))
        timer.setEventHandler { [weak self] in
            guard let self, !self.terminal else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now-self.startedAt >= self.totalTimeout { self.fail(URLError(.timedOut)); return }
            // A tiny trickle must not keep a practically dead transfer alive.
            // Known-length media can retry with a checked overlapping range;
            // unknown transcodes retain the longer budget for prefix replay.
            let budget = self.length == nil ? self.idleTimeout : min(20, self.idleTimeout)
            if now-self.lastUsefulProgress >= budget, let task = self.task, self.watchdogTimedOutTask == nil {
                // Route the watchdog through the same bounded reconnect path as
                // URLSession timeouts. Failing here used to bypass both retries.
                self.watchdogTimedOutTask = task.taskIdentifier
                PlaybackDiagnostics.shared.record("progressive_no_useful_progress", ["buffer_id":self.bufferID,"bytes":self.bytes,"useful_idle":now-self.lastUsefulProgress,"budget":budget])
                task.cancel()
            }
        }
        timer.resume()
    }
    private func requestDownload() {
        // The backoff is not time spent waiting for bytes on this connection.
        lastProgress = ProcessInfo.processInfo.systemUptime
        lastUsefulProgress = lastProgress; requestBytes = 0; usefulRequestBytes = 0
        requestStartBytes = bytes
        var request = URLRequest(url: streamURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: idleTimeout)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        resumingRange = bytes > 0 && length != nil
        // Some Subsonic servers omit a strong ETag. Compare a 64 KiB overlap
        // before appending, in addition to checking the real Content-Range and
        // total length. Never range-seek an unknown-length transcode.
        resumeStart = resumingRange ? max(0, bytes - 65_536) : 0
        replayOffset = 0
        if resumingRange {
            request.setValue("bytes=\(resumeStart)-", forHTTPHeaderField: "Range")
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        task = session.dataTask(with: request); task?.resume()
    }
    func waitPreRoll() async throws {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                work.async {
                    if self.cancelled { continuation.resume(throwing: CancellationError()) }
                    else if let error = self.error { continuation.resume(throwing: error) }
                    else if self.preRollFired { continuation.resume() }
                    else { self.waiters[id] = continuation; self.begin() }
                }
            }
            try Task.checkCancellation()
        }, onCancel: { self.cancel() })
    }
    func playbackURL() async throws -> URL {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler(operation: { try await server.start() }, onCancel: { self.cancel() })
    }
    func cancel() {
        // Stops local pending reads immediately, including a listener still starting.
        server.stop()
        work.async {
            self.cancelled = true
            if !self.terminal { self.fail(CancellationError()) }
            self.session.invalidateAndCancel()
        }
    }
    private func publish(complete: Bool = false, error: Error? = nil) {
        server.update(bytes: bytes, length: length, mime: mime, complete: complete, error: error)
        streamingSource.updateAvailable(bytes,length:length ?? -1,complete:complete,failed:error != nil)
    }
    private func firePreRoll() {
        guard !preRollFired else { return }; preRollFired = true
        let pending = waiters.values; waiters = [:]; pending.forEach { $0.resume() }
    }
    private func fail(_ failure: Error) {
        guard !terminal else { return }
        terminal = true; error = failure
        timer?.cancel(); timer = nil; task?.cancel(); session.invalidateAndCancel()
        try? file?.close(); file = nil
        publish(error: failure)
        if !preRollFired { try? FileManager.default.removeItem(at: fileURL) }
        let pending = waiters.values; waiters = [:]; pending.forEach { $0.resume(throwing: failure) }
        PlaybackDiagnostics.shared.record("progressive_download_failed", PlaybackDiagnostics.failure(failure).merging(["buffer_id": bufferID, "bytes": bytes]) { _,new in new })
        onFail?(failure)
    }
    private func validateAndFinish() {
        guard !terminal else { return }
        timer?.cancel(); timer = nil
        do { try Self.validateSize(bytes, expected: length ?? -1); try file?.synchronize(); try file?.close(); file = nil }
        catch { fail(error); return }
        let size = bytes
        Task { [self] in
            do {
                var duration = expectedDuration
                if !skipValidation {
                    let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                    duration = try await asset.load(.duration).seconds
                    guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw MusicError("服务器返回的文件没有可播放音轨") }
                    try Self.validateDuration(duration, expected: expectedDuration)
                }
                let song = PreparedSong(url: fileURL, duration: duration, temporary: false)
                work.async {
                    guard !self.terminal else { return }
                    self.result = song; self.terminal = true; self.length = size
                    self.firePreRoll(); self.publish(complete: true)
                    self.session.finishTasksAndInvalidate()
                    PlaybackDiagnostics.shared.record("progressive_download_completed", ["buffer_id": self.bufferID, "bytes": size, "actual_duration": song.duration])
                    self.onComplete?(song)
                }
            } catch { work.async { self.fail(error) } }
        }
    }
    static func validateSize(_ size: Int64, expected: Int64) throws { try SongBuffer.validateSize(size, expected: expected) }
    static func validateDuration(_ duration: Double, expected: Double) throws { try SongBuffer.validateDuration(duration, expected: expected) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !terminal, let http = response as? HTTPURLResponse else { completionHandler(.cancel); fail(URLError(.badServerResponse)); return }
        if resumingRange, http.statusCode == 206 {
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let parts = range.replacingOccurrences(of: "bytes ", with: "").split(separator: "/")
            let offset = parts.first?.split(separator: "-").first.flatMap { Int64($0) }
            let total = parts.count == 2 ? Int64(parts[1]) : nil
            let end = parts.first?.split(separator: "-").last.flatMap { Int64($0) }
            guard offset == resumeStart, total == length, end == (length ?? 0) - 1,
                  http.expectedContentLength == -1 || http.expectedContentLength == (length ?? 0) - resumeStart,
                  validator == nil || http.value(forHTTPHeaderField: "ETag") == validator else {
                completionHandler(.cancel); fail(MusicError("服务器不支持安全续传，请点击播放重试")); return
            }
            replayOffset = resumeStart
        } else {
            // A server may ignore Range and return 200. In that case compare
            // the entire existing prefix, rather than appending from byte zero.
            guard http.statusCode == 200 else { completionHandler(.cancel); fail(ServerHTTPError(status: http.statusCode)); return }
            let newLength = http.expectedContentLength > 0 ? http.expectedContentLength : nil
            if bytes > 0, let length, let newLength, length != newLength {
                completionHandler(.cancel); fail(MusicError("重连后的歌曲内容已变化，请重试")); return
            }
            if bytes > 0, let validator, http.value(forHTTPHeaderField: "ETag") != validator {
                completionHandler(.cancel); fail(MusicError("重连后的歌曲内容已变化，请重试")); return
            }
            if resumingRange, newLength != length {
                completionHandler(.cancel); fail(URLError(.badServerResponse)); return
            }
            length = newLength
            let etag = http.value(forHTTPHeaderField: "ETag")
            if bytes == 0 { validator = etag?.hasPrefix("\"") == true ? etag : nil }
            replayOffset = 0
        }
        guard length == nil || length! <= Self.fileLimit else {
            completionHandler(.cancel); fail(MusicError("歌曲超过 64 MB 临时缓冲上限，请降低转码码率")); return
        }
        mime = http.mimeType?.hasPrefix("audio/") == true ? http.mimeType! : "audio/mpeg"
        PlaybackDiagnostics.shared.record("progressive_http_response", ["buffer_id": bufferID,"http_status":http.statusCode,"expected_bytes":length ?? -1,"retry":retries,"reconnects":reconnects,"verified_range_available":validator != nil && length != nil,"requested_offset":resumeStart,"etag_present":http.value(forHTTPHeaderField:"ETag") != nil,"range_advertised":http.value(forHTTPHeaderField:"Accept-Ranges") == "bytes"])
        publish(); completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !terminal else { return }
        do {
            lastProgress = ProcessInfo.processInfo.systemUptime
            var payload = data
            // Check the requested overlap, or the full prefix if the server
            // ignored Range / the original length was unknown.
            if replayOffset < bytes {
                let count = Int(min(Int64(payload.count), bytes-replayOffset))
                let reader = try FileHandle(forReadingFrom: fileURL); defer { try? reader.close() }
                try reader.seek(toOffset: UInt64(replayOffset))
                guard try reader.read(upToCount: count) == Data(payload.prefix(count)) else { throw MusicError("重连后的转码内容不同，已暂停以避免重复播放") }
                replayOffset += Int64(count); payload = Data(payload.dropFirst(count))
            }
            requestBytes += Int64(data.count)
            if requestBytes-usefulRequestBytes >= 16_384 {
                usefulRequestBytes = requestBytes; lastUsefulProgress = lastProgress
            }
            guard !payload.isEmpty else { return }
            guard bytes + Int64(payload.count) <= Self.fileLimit else { throw MusicError("歌曲超过 64 MB 临时缓冲上限") }
            if lastSpaceCheck < 0 || bytes-lastSpaceCheck >= 1_048_576 {
                lastSpaceCheck = bytes
                let free = try fileURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                guard free >= 64 * 1024 * 1024 else { throw MusicError("手机剩余空间不足，已停止临时缓冲") }
            }
            guard let file else { throw CocoaError(.fileWriteUnknown) }
            try file.write(contentsOf: payload)
            bytes += Int64(payload.count); replayOffset = bytes
            if let length, bytes > length { throw URLError(.badServerResponse) }
            // Bound consecutive failed recoveries, not all outages in a song.
            // Only new, written audio restores the budget: replaying an overlap
            // or an ignored Range prefix must not make a dead transfer retry forever.
            if retries > 0, bytes-requestStartBytes >= 65_536 {
                PlaybackDiagnostics.shared.record("progressive_recovery_progress", ["buffer_id":bufferID,"bytes":bytes,"new_bytes":bytes-requestStartBytes,"previous_retry":retries,"reconnects":reconnects])
                retries = 0
            }
            publish()
            if bytes >= preRollBytes { firePreRoll() }
            if bytes-lastReport >= 524_288 {
                lastReport = bytes
                PlaybackDiagnostics.shared.record("progressive_download_progress", ["buffer_id": bufferID,"bytes":bytes,"expected_bytes":length ?? -1])
            }
            // Only didCompleteWithError(nil) means HTTP EOF. In particular -1
            // (unknown Content-Length) must NEVER finish this download early.
        } catch { fail(error) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !terminal else { return }
        let failure: Error? = watchdogTimedOutTask == task.taskIdentifier ? URLError(.timedOut) : error
        watchdogTimedOutTask = nil; self.task = nil
        if let error = failure {
            if ServerRetry.allowed(error), retries < 2 {
                retries += 1; reconnects += 1; lastProgress = ProcessInfo.processInfo.systemUptime
                PlaybackDiagnostics.shared.record("progressive_reconnect", ["buffer_id":bufferID,"bytes":bytes,"attempt":retries,"reconnects":reconnects,"verified_range":validator != nil && length != nil,"overlap_range":length != nil && bytes > 0])
                work.asyncAfter(deadline: .now() + Double(retries * 2)) { [weak self] in
                    guard let self, !self.terminal else { return }; self.requestDownload()
                }
            } else { fail(error) }
        } else { validateAndFinish() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let old = task.originalRequest?.url, let new = request.url,
              old.host == new.host, old.port == new.port, old.scheme == new.scheme else { completionHandler(nil); return }
        completionHandler(request)
    }
}
