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

