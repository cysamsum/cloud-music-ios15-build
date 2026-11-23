import Foundation
import AVFoundation
import MediaPlayer
import Combine
import UIKit

actor AudioCache {
    static let shared = AudioCache()
    let root: URL
    private var writing = Set<String>()
    private let limitOverride: Int64?
    init(directory: URL? = nil, limit: Int64? = nil) {
        root = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Audio", isDirectory: true)
        limitOverride = limit
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    var limit: Int64 { limitOverride ?? Int64(max(0, UserDefaults.standard.integer(forKey: "cacheMB"))) * 1024 * 1024 }
    func location(_ track: Track, server: Server) -> URL {
        let key = server.identity + "|" + track.key
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(hash + ".mp3")
    }
    func cached(_ track: Track, server: Server) -> URL? {
        let url = location(track, server: server)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }
    func playable(_ track: Track, server: Server) async throws -> (url: URL, duration: Double)? {
        guard let url = cached(track, server: server) else { return nil }
        do {
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await asset.load(.duration).seconds
            try SongBuffer.validateDuration(duration, expected: track.duration)
            try Task.checkCancellation()
            return (url,duration)
        } catch {
            if OperationCancellation.contains(error) { throw error }
            // An older build may have retained a truncated/repeated server stream.
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
    func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
    }
    func size(_ url: URL) -> Int64 { Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    func usage() -> Int64 { files().reduce(0) { $0 + size($1) } }
    func trim(reserving: Int64 = 0, protect: URL? = nil) throws {
        var used = usage()
        let sorted = files().filter { $0 != protect && !writing.contains($0.lastPathComponent) }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) <
            ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for url in sorted where used + reserving > limit {
            let bytes = size(url); try FileManager.default.removeItem(at: url); used -= bytes
        }
        guard used + reserving <= limit else { throw MusicError("缓存空间不足，请提高上限或停止播放后清理") }
    }
    func clear(protect: URL?) throws {
        for url in files() where url != protect && !writing.contains(url.lastPathComponent) { try FileManager.default.removeItem(at: url) }
    }
    func retainComplete(_ song: PreparedSong, track: Track, server: Server, protect: URL?) throws -> URL? {
        PlaybackDiagnostics.shared.record("cache_save_attempt",["track_key":PlaybackDiagnostics.identity(track.key),"kind":track.kind,"limit":limit,"used":usage(),"input_bytes":size(song.url),"local":song.url.isFileURL])
        guard limit > 0, track.kind == "song", song.url.isFileURL else { return nil }
        try Task.checkCancellation()
        if let existing = cached(track, server: server) { return existing }
        let bytes = size(song.url)
        guard bytes > 0, bytes <= limit else { throw MusicError("歌曲超过离线缓存上限，本次仅使用临时缓冲") }
        let target = location(track, server: server), temporary = target.appendingPathExtension("part")
        guard !writing.contains(temporary.lastPathComponent) else { return nil }
        writing.insert(temporary.lastPathComponent)
        defer { writing.remove(temporary.lastPathComponent); try? FileManager.default.removeItem(at: temporary) }
        try trim(reserving: bytes, protect: protect)
        let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > bytes + 64 * 1024 * 1024 else { throw MusicError("剩余空间不足，本次仅使用临时缓冲") }
        try FileManager.default.copyItem(at: song.url, to: temporary)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: target)
        PlaybackDiagnostics.shared.record("cache_saved",["track_key":PlaybackDiagnostics.identity(track.key),"bytes":bytes,"used":usage(),"limit":limit])
        return target
    }
    func download(_ track: Track, server: Server, protect: URL?) async throws {
        guard track.kind != "radio" else { throw MusicError("直播电台不能下载") }
        guard limit > 0 else { throw MusicError("请先在设置中开启本地缓存") }
        if cached(track, server: server) != nil { return }
        let target = location(track, server: server), temporary = target.appendingPathExtension("part")
        guard !writing.contains(temporary.lastPathComponent) else { throw MusicError("正在下载这首音频") }
        writing.insert(temporary.lastPathComponent)
        defer { writing.remove(temporary.lastPathComponent); try? FileManager.default.removeItem(at: temporary) }
        let library = server == Credentials.load() ? Library() : Library(server:server)
        let source = try await library.playbackSource(track)
        let (bytes, response) = try await HTTPClient.shared.session.bytes(from: source.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MusicError("音频下载失败") }
        if response.expectedContentLength > limit { throw MusicError("单个音频超过缓存上限") }
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var buffer = Data(), total: Int64 = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                total += Int64(buffer.count)
                guard total <= limit else { throw MusicError("音频超过缓存上限，已停止下载") }
                try trim(reserving: Int64(buffer.count), protect: protect)
                let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
                guard free > Int64(buffer.count) + 64 * 1024 * 1024 else { throw MusicError("手机剩余空间不足，已停止下载") }
                try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
            }
        }
        guard total + Int64(buffer.count) <= limit else { throw MusicError("音频超过缓存上限") }
        try trim(reserving: Int64(buffer.count), protect: protect)
        try handle.write(contentsOf: buffer)
        try handle.synchronize()
        try FileManager.default.moveItem(at: temporary, to: target)
    }
}

import CryptoKit

enum IntegrationFixtureGuard {
    static var active: Bool {
        #if DEBUG
        return IntegrationFixture.enabled
        #else
        return false
        #endif
    }
}
