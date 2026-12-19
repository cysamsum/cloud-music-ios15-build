import Foundation
import AVFoundation
import Darwin

enum OperationCancellation {
    static func contains(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let value = error as NSError
        if value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled { return true }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { return contains(underlying) }
        return false
    }
}

final class PreparedSong: Sendable {
    let url: URL
    let duration: Double
    let temporary: Bool
    init(url: URL, duration: Double, temporary: Bool) { self.url = url; self.duration = duration; self.temporary = temporary }
    deinit { if temporary { try? FileManager.default.removeItem(at: url) } }
}

// Delegate callbacks arrive on the session's serial delegate queue. Only the
// rejection reason is read from the awaiting Swift task, so protect that value.
private final class SongDownloadGuard: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let limit: Int64
    private let lock = NSLock()
    private var rejection: String?
    private var lastSpaceCheck: Int64 = -1
    private var latestBytes: Int64 = 0
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var lastReport = 0.0
    let bufferID: String
    var progress: (bytes:Int64,idle:Double) {
        lock.lock(); defer { lock.unlock() }
        return (latestBytes,ProcessInfo.processInfo.systemUptime-lastProgress)
    }
    init(limit: Int64, bufferID:String) { self.limit = limit; self.bufferID = bufferID }
    var reason: String? { lock.lock(); defer { lock.unlock() }; return rejection }
    private func reject(_ reason: String, task: URLSessionTask) {
        lock.lock(); rejection = reason; lock.unlock(); task.cancel()
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); latestBytes = totalBytesWritten; lastProgress = now; lock.unlock()
        if now-lastReport >= 5 {
            lastReport = now
            PlaybackDiagnostics.shared.record("buffer_download_progress",["buffer_id":bufferID,"bytes":totalBytesWritten,"expected_bytes":totalBytesExpectedToWrite])
        }
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            reject("单首歌曲超过 64 MB 临时缓冲上限，请降低服务器转码码率", task: downloadTask); return
        }
        if lastSpaceCheck < 0 || totalBytesWritten - lastSpaceCheck >= 1024 * 1024 {
            lastSpaceCheck = totalBytesWritten
            let free = (try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            if free < 64 * 1024 * 1024 { reject("手机剩余空间不足，已停止临时缓冲", task: downloadTask) }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let old = task.originalRequest?.url, let new = request.url,
              old.host == new.host, old.port == new.port, old.scheme == new.scheme else { completionHandler(nil); return }
        completionHandler(request)
    }
}

/// At most the playing song and one prefetched song are retained by MusicPlayer.
/// These files are temporary playback buffers, separate from the offline cache.
actor SongBuffer {
    static let shared = SongBuffer()
    static let fileLimit: Int64 = 64 * 1024 * 1024
    let root: URL
    private let session: URLSession
    private let idleTimeout: Double
    private let totalTimeout: Double
    init(directory: URL? = nil, session: URLSession? = nil, idleTimeout: Double = 45, totalTimeout: Double = 600) {
        self.idleTimeout = idleTimeout; self.totalTimeout = totalTimeout
        root = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PlaybackTemporary", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // This actor is the sole owner; leftovers from a terminated process are safe to remove.
        for file in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: file) }
        if let session { self.session = session } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = totalTimeout
            config.urlCache = nil; config.httpCookieStorage = nil; config.httpMaximumConnectionsPerHost = 2
            self.session = URLSession(configuration: config)
        }
    }
    func prepare(_ url: URL, expectedDuration: Double) async throws -> PreparedSong {
        try Task.checkCancellation()
        if url.isFileURL { return PreparedSong(url: url, duration: expectedDuration, temporary: false) }
        let bufferID = UUID().uuidString
        PlaybackDiagnostics.shared.record("buffer_download_started",["buffer_id":bufferID,"expected_duration":expectedDuration,"endpoint_id":PlaybackDiagnostics.identity(url.host ?? "")])
        let guardrail = SongDownloadGuard(limit: Self.fileLimit,bufferID:bufferID)
        let downloaded: URL, response: URLResponse
        do {
            let session = self.session, idle = idleTimeout, total = totalTimeout
            var request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:idle)
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
            (downloaded,response) = try await withThrowingTaskGroup(of:(URL,URLResponse).self) { group in
                group.addTask { try await session.download(for:request,delegate:guardrail) }
                group.addTask {
                    let started = ProcessInfo.processInfo.systemUptime
                    while true {
                        try await Task.sleep(for:.seconds(min(1,max(0.05,idle/4))))
                        let progress = guardrail.progress
                        if progress.idle >= idle || ProcessInfo.processInfo.systemUptime-started >= total {
                            PlaybackDiagnostics.shared.record("buffer_watchdog_timeout",["buffer_id":bufferID,"bytes":progress.bytes,"idle_seconds":progress.idle])
                            throw URLError(.timedOut)
                        }
                    }
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } catch {
            PlaybackDiagnostics.shared.record("buffer_download_failed",PlaybackDiagnostics.failure(error).merging(["buffer_id":bufferID,"limit_rejected":guardrail.reason != nil,"bytes":guardrail.progress.bytes]) { _,new in new })
            if let reason = guardrail.reason { throw MusicError(reason) }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw ServerHTTPError(status: http.statusCode) }
        let size = Int64(try downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        PlaybackDiagnostics.shared.record("buffer_http_completed",["buffer_id":bufferID,"http_status":http.statusCode,"bytes":size,"expected_bytes":response.expectedContentLength,"mime":response.mimeType ?? "unknown"])
        try Self.validateSize(size, expected: response.expectedContentLength)
        let destination = root.appendingPathComponent(UUID().uuidString + ".mp3")
        try FileManager.default.moveItem(at: downloaded, to: destination)
        do {
            let asset = AVURLAsset(url: destination, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration).seconds
            guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw MusicError("服务器返回的文件没有可播放音轨") }
            try Self.validateDuration(duration, expected: expectedDuration)
            try Task.checkCancellation()
            PlaybackDiagnostics.shared.record("buffer_validated",["buffer_id":bufferID,"file_id":PlaybackDiagnostics.identity(destination.lastPathComponent),"actual_duration":duration,"expected_duration":expectedDuration,"bytes":size])
            return PreparedSong(url: destination, duration: duration, temporary: true)
        } catch { PlaybackDiagnostics.shared.record("buffer_validation_failed",PlaybackDiagnostics.failure(error).merging(["buffer_id":bufferID]) { _,new in new }); try? FileManager.default.removeItem(at: destination); throw error }
    }
    static func validateSize(_ size: Int64, expected: Int64) throws {
        guard size > 0, size <= fileLimit else { throw MusicError("歌曲为空或超过 64 MB 临时缓冲上限") }
        guard expected <= 0 || expected == size else { throw URLError(.networkConnectionLost) }
    }
    static func validateDuration(_ duration: Double, expected: Double) throws {
        guard duration.isFinite, duration > 0 else { throw MusicError("无法读取歌曲时长，请检查服务器 MP3 转码") }
        if expected.isFinite, expected > 0, abs(duration - expected) > max(10, expected * 0.05) {
            throw MusicError("服务器返回的音频时长与歌曲不符，已停止播放，避免截断或重复。请检查服务器转码和曲库时长。")
        }
    }
    func release(_ song: PreparedSong?) {
        guard let song, song.temporary, song.url.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: song.url)
    }
}

// AVSub 式渐进缓冲:下载 Subsonic 流的同时把字节追加写进本地文件
// (对应 CachingChannelWrapperFileBuffer 的 didReceiveData/cacheTrackData),
// 播放不必等整首歌下完,达到预滚阈值即可开始,之后继续写满整个文件。
final class GrowingFileLoader: NSObject, AVAssetResourceLoaderDelegate {
    let fileURL: URL
    let totalBytes: Int64
    private var pending: [AVAssetResourceLoadingRequest] = []
    private let lock = NSLock()
    init(fileURL: URL, totalBytes: Int64) { self.fileURL = fileURL; self.totalBytes = totalBytes; super.init() }
    func flush() { lock.lock(); let p = pending; pending = []; lock.unlock(); for r in p { serve(r) } }
    private func serve(_ r: AVAssetResourceLoadingRequest) {
        let off = r.dataRequest.offset
        if let info = r.contentInformationRequest { info.byteRangeLength = max(0, totalBytes - off); info.isByteRangeAccessSupported = true }
        guard off < totalBytes else { r.finishLoading(); return }
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { r.finishLoading(); return }
        defer { try? fh.close() }
        _ = fh.seek(toFileOffset: UInt64(off))
        let want = min(Int64(max(r.dataRequest.maximumLength, 1)), totalBytes - off)
        let data = fh.readData(ofLength: Int(min(want, 262144)))
        if data.isEmpty { lock.lock(); pending.append(r); lock.unlock(); return }
        r.dataRequest.respond(with: data)
        if off + Int64(data.count) >= totalBytes { r.finishLoading() }
    }
    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool { serve(request); return true }
}
enum ProgressivePolicy {
    static func bytesPerSecond(bitRateKbps: Int) -> Double { Double(max(bitRateKbps, 32)) * 125 }
    /// 预滚字节:约 20 秒音频,限制在 768 KB 到 4 MB 之间,慢网也能很快出声。
    static func preRollBytes(expectedDuration: Double, bitRateKbps: Int) -> Int64 {
        let seconds = min(12, max(4, expectedDuration.isFinite && expectedDuration > 0 ? expectedDuration : 12))
        let raw = seconds * bytesPerSecond(bitRateKbps: bitRateKbps)
        return Int64(min(max(raw, 64 * 1024), 4 * 1024 * 1024))
    }
    /// 完整文件就绪后,何时把播放项换到已写满的本地文件。
    static func shouldSwap(elapsed: Double, partialSeconds: Double, ready: Bool) -> Bool {
        guard ready else { return false }
        return elapsed < 3 || elapsed >= partialSeconds - 4
    }
    /// 当前曲结束前 10 秒预载下一曲的一部分(AVSub audioPreloadBuffer 式)。
    static let preloadLead: Double = 10
    enum EndAction { case swap, retry, wait, stop }
    /// 部分文件播到末尾时的处置:已下完就换文件;失败且还有重试名额就重下;还在下就等。
    static func endAction(ready: Bool, failed: Bool, retries: Int) -> EndAction {
        if ready { return .swap }
        if failed { return retries < 2 ? .retry : .stop }
        return .wait
    }
}

final class ProgressiveSongBuffer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let fileLimit: Int64 = 64 * 1024 * 1024
    let fileURL: URL
    let streamURL: URL
    let expectedDuration: Double
    let preRollBytes: Int64
    let partialSeconds: Double
    private let idleTimeout: Double
    private let totalTimeout: Double
    private var session: URLSession!
    private let lock = NSLock()
    private let file: FileHandle
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var preRollFired = false
    private var finished = false
    var isFinished: Bool { finished }
    private let skipValidation: Bool
    private let resumeBytes: Int64
    private let resumeFile: URL?
    let loader: GrowingFileLoader
    private var bytes: Int64 = 0
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var lastReport: Int64 = 0
    private var prerollContinuation: CheckedContinuation<Void, Error>?
    private let bufferID = UUID().uuidString
    var onPreRoll: (() -> Void)?
    var onComplete: ((PreparedSong) -> Void)?
    var onFail: ((Error) -> Void)?
    private(set) var completedSong: PreparedSong?
    private(set) var failure: Error?
    var progress: (bytes: Int64, idle: Double) {
        lock.lock(); defer { lock.unlock() }
        return (bytes, ProcessInfo.processInfo.systemUptime - lastProgress)
    }
    init(url: URL, expectedDuration: Double, bitRateKbps: Int, directory: URL? = nil, idleTimeout: Double = 90, totalTimeout: Double = 900, skipValidation: Bool = false, resumeBytes: Int64 = 0, resumeFile: URL? = nil) {
        self.skipValidation = skipValidation
        self.resumeBytes = resumeBytes
        self.resumeFile = resumeFile
        self.loader = GrowingFileLoader(fileURL: fileURL, totalBytes: Int64(max(0, expectedDuration) * ProgressivePolicy.bytesPerSecond(bitRateKbps: bitRateKbps)))
        self.expectedDuration = expectedDuration
        self.idleTimeout = idleTimeout; self.totalTimeout = totalTimeout
        preRollBytes = ProgressivePolicy.preRollBytes(expectedDuration: expectedDuration, bitRateKbps: bitRateKbps)
        partialSeconds = Double(preRollBytes) / ProgressivePolicy.bytesPerSecond(bitRateKbps: bitRateKbps)
        self.streamURL = url
        let root = directory ?? SongBuffer.shared.root
        fileURL = root.appendingPathComponent(UUID().uuidString + ".mp3")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        file = FileHandle(fileDescriptor: fd)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = idleTimeout; config.timeoutIntervalForResource = totalTimeout
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpMaximumConnectionsPerHost = 2
        super.init()
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }
    deinit { try? file.close() }
    func start() {
        var request = URLRequest(url: streamURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: idleTimeout)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        task = session.dataTask(with: request)
        task?.resume()
        PlaybackDiagnostics.shared.record("progressive_download_started", ["buffer_id": bufferID, "expected_duration": expectedDuration, "pre_roll_bytes": preRollBytes, "endpoint_id": PlaybackDiagnostics.identity(streamURL.host ?? "")])
        let idle = idleTimeout, total = totalTimeout
        Task { [weak self] in
            guard let self else { return }
            while true {
                try? await Task.sleep(for: .seconds(min(1, max(0.05, idle / 4))))
                let progress = self.progress
                if progress.idle >= idle || ProcessInfo.processInfo.systemUptime - self.startedAt >= total {
                    PlaybackDiagnostics.shared.record("progressive_watchdog_timeout", ["buffer_id": self.bufferID, "bytes": progress.bytes, "idle_seconds": progress.idle])
                    self.fail(URLError(.timedOut))
                    return
                }
                if self.finished { return }
            }
        }
    }
    func waitPreRoll() async throws {
        if preRollFired { return }
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock(); prerollContinuation = continuation; lock.unlock()
            if preRollFired { continuation.resume() }
        }
    }
    func cancel() {
        lock.lock(); let wasFinished = finished; lock.unlock()
        task?.cancel()
        if !wasFinished { try? FileManager.default.removeItem(at: fileURL) }
    }
    private func firePreRoll() {
        lock.lock()
        let continuation = prerollContinuation; prerollContinuation = nil
        preRollFired = true
        lock.unlock()
        continuation?.resume()
        onPreRoll?()
    }
    private func fail(_ error: Error) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true; failure = error
        let continuation = prerollContinuation; prerollContinuation = nil
        let keep = preRollFired
        lock.unlock()
        task?.cancel()
        if !keep { try? FileManager.default.removeItem(at: fileURL) }
        PlaybackDiagnostics.shared.record("progressive_download_failed", PlaybackDiagnostics.failure(error).merging(["buffer_id": bufferID, "bytes": progress.bytes]) { _, new in new })
        continuation?.resume(throwing: error)
        onFail?(error)
    }
    private func succeed() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let size = bytes
        lock.unlock()
        Task { [fileURL, expectedDuration, bufferID] in
            do {
                if skipValidation {
                    let song = PreparedSong(url: fileURL, duration: expectedDuration > 0 ? expectedDuration : 0, temporary: true)
                    lock.lock(); completedSong = song; lock.unlock()
                    onComplete?(song)
                    return
                }
                try ProgressiveSongBuffer.validateSize(size, expected: response?.expectedContentLength ?? -1)
                let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let duration = try await asset.load(.duration).seconds
                guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw MusicError("服务器返回的文件没有可播放音轨") }
                try ProgressiveSongBuffer.validateDuration(duration, expected: expectedDuration)
                let song = PreparedSong(url: fileURL, duration: duration, temporary: true)
                PlaybackDiagnostics.shared.record("progressive_download_completed", ["buffer_id": bufferID, "bytes": size, "actual_duration": duration])
                lock.lock(); completedSong = song; lock.unlock()
                onComplete?(song)
            } catch {
                PlaybackDiagnostics.shared.record("progressive_validation_failed", PlaybackDiagnostics.failure(error).merging(["buffer_id": bufferID]) { _, new in new })
                onFail?(error)
            }
        }
    }
    static func validateSize(_ size: Int64, expected: Int64) throws {
        guard size > 0, size <= fileLimit else { throw MusicError("歌曲为空或超过 64 MB 临时缓冲上限") }
        guard expected <= 0 || expected == size else { throw URLError(.networkConnectionLost) }
    }
    static func validateDuration(_ duration: Double, expected: Double) throws {
        guard duration.isFinite, duration > 0 else { throw MusicError("无法读取歌曲时长,请检查服务器 MP3 转码") }
        if expected.isFinite, expected > 0, abs(duration - expected) > max(10, expected * 0.05) {
            throw MusicError("服务器返回的音频时长与歌曲不符,已停止播放,避免截断或重复。请检查服务器转码和曲库时长。")
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); lastProgress = ProcessInfo.processInfo.systemUptime; bytes += Int64(data.count); let current = bytes; lock.unlock()
        try? file.write(contentsOf: data)
        if current - lastReport >= 512 * 1024 {
            lastReport = current
            PlaybackDiagnostics.shared.record("progressive_download_progress", ["buffer_id": bufferID, "bytes": current, "pre_roll_bytes": preRollBytes])
        }
        if !preRollFired, current >= preRollBytes { firePreRoll() }
        lock.lock(); let expected = response?.expectedContentLength; lock.unlock()
        if let expected, current >= expected { Task { [weak self] in try? await Task.sleep(for: .milliseconds(300)); self?.succeed() } }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse { lock.lock(); self.response = http; lock.unlock() }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { fail(error); return }
        guard let http = response as? HTTPURLResponse else { fail(URLError(.badServerResponse)); return }
        guard http.statusCode == 200 else { fail(ServerHTTPError(status: http.statusCode)); return }
        succeed()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let old = task.originalRequest?.url, let new = request.url,
              old.host == new.host, old.port == new.port, old.scheme == new.scheme else { completionHandler(nil); return }
        completionHandler(request)
    }
}
