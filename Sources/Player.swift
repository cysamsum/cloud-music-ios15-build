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
    func download(_ track: Track, server: Server, protect: URL?) async throws {
        guard track.kind != "radio" else { throw MusicError("直播电台不能下载") }
        guard limit > 0 else { throw MusicError("请先在设置中开启本地缓存") }
        if cached(track, server: server) != nil { return }
        let target = location(track, server: server), temporary = target.appendingPathExtension("part")
        guard !writing.contains(temporary.lastPathComponent) else { throw MusicError("正在下载这首音频") }
        writing.insert(temporary.lastPathComponent)
        defer { writing.remove(temporary.lastPathComponent); try? FileManager.default.removeItem(at: temporary) }
        let (bytes, response) = try await HTTPClient.shared.session.bytes(from: Library(server: server).stream(track))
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

@MainActor
final class MusicPlayer: ObservableObject {
    static let shared = MusicPlayer()
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var elapsed: Double = 0
    @Published var playing = false
    @Published var buffering = false
    @Published var duration: Double = 0
    @Published var effectsStatus = "播放后显示音效状态"
    @Published var presentationRequest=0
    @Published var error = ""
    @Published var repeatQueue = false
    @Published var shuffle = false
    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    private let player = AVPlayer()
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var token = UUID()
    private var itemObserver: NSKeyValueObservation?
    private var stateObserver: NSKeyValueObservation?
    private var artworkTask: Task<Void,Never>?
    private var artwork: UIImage?
    private(set) var localURL: URL?
    private(set) var sourceIdentity=""

    private init() {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if time.seconds.isFinite { self.elapsed = max(0, time.seconds) }
                if let value = self.player.currentItem?.duration.seconds, value.isFinite, value>0 { self.duration=value }
                let status=CMGetAudioEffectsStatus()
                self.effectsStatus=status<0 ? "当前输出格式未启用音效，保留原声播放" : CMGetAudioEffectsFrames()>0 ? "音效处理已接入当前音频" : "等待音频输出"
                if self.playing && Int(self.elapsed) % 15 == 0 { self.saveQueue() }
                if let failure = self.player.currentItem?.error, self.error.isEmpty {
                    self.error = "音频播放失败，请检查服务器转码或网络"; self.playing = false
                    _ = failure
                }
            }
        }
        stateObserver=player.observe(\.timeControlStatus,options:[.new]) { [weak self] _,_ in
            Task { @MainActor in
                guard let self else { return }
                self.buffering=self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.playing=self.player.timeControlStatus != .paused
                self.updateNowPlaying()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, note.object as? AVPlayerItem === self.player.currentItem else { return }
                await self.next()
            }
        }
        let remote = MPRemoteCommandCenter.shared()
        remote.playCommand.addTarget { _ in Task { @MainActor in self.resume() }; return .success }
        remote.pauseCommand.addTarget { _ in Task { @MainActor in self.pause() }; return .success }
        remote.togglePlayPauseCommand.addTarget { _ in Task { @MainActor in self.toggle() }; return .success }
        remote.nextTrackCommand.addTarget { _ in Task { @MainActor in await self.next() }; return .success }
        remote.previousTrackCommand.addTarget { _ in Task { @MainActor in await self.previous() }; return .success }
        remote.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self.seek(e.positionTime) }; return .success
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.began.rawValue { Task { @MainActor in self?.pause() } }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        }
    }
    func play(_ tracks: [Track], at selected: Int = 0) async throws {
        guard tracks.indices.contains(selected) else { throw MusicError("没有可以播放的音频") }
        let request = UUID(); token = request
        player.pause(); playing = false
        let server = Credentials.load(), track = tracks[selected]
        let local = await AudioCache.shared.cached(track, server: server)
        let url = try local ?? Library(server: server).stream(track)
        guard token == request else { throw CancellationError() }
        do { try PlaybackAudioSession.activate() }
        catch { throw MusicError(Self.failure(error,stage:"音频输出初始化失败")) }
        EqualizerSettings.shared.apply()
        queue = tracks; index = selected; elapsed = 0; duration=track.duration; error = ""; localURL = local; artwork=nil
        sourceIdentity=SHA256.hash(data:Data(server.identity.utf8)).map { String(format:"%02x",$0) }.joined()
        let item=AVPlayerItem(url:url)
        effectsStatus=await PlaybackAudioEffects.attach(to:item,radio:track.kind=="radio") ? "等待音频输出" : "音效初始化失败，保留原声播放"
        guard token==request else { throw CancellationError() }
        itemObserver=item.observe(\.status,options:[.new]) { [weak self] item,_ in
            Task { @MainActor in
                guard let self,self.player.currentItem===item else { return }
                if item.status == .failed {
                    self.error=Self.failure(item.error ?? MusicError("服务器没有返回可播放音频"),stage:"播放失败")
                    self.playing=false; self.buffering=false
                }
            }
        }
        player.replaceCurrentItem(with: item)
        player.play(); playing = true; presentationRequest += 1; updateNowPlaying(); saveQueue()
        artworkTask?.cancel()
        artworkTask=Task {
            let result=await ArtworkStore.shared.load(track,server:server,online:UserDefaults.standard.object(forKey:"autoAlbumCover") as? Bool ?? true)
            guard !Task.isCancelled,token==request else { return }
            artwork=result?.image; updateNowPlaying()
        }
    }
    func insert(_ tracks: [Track], next: Bool) async throws {
        if current == nil { try await play(tracks); return }
        queue.insert(contentsOf: tracks, at: next ? min(index + 1, queue.count) : queue.count)
        saveQueue()
    }
    func next() async {
        guard !queue.isEmpty else { return }
        let next = shuffle && queue.count > 1 ? queue.indices.filter { $0 != index }.randomElement()! : index + 1
        if next >= queue.count && !repeatQueue { pause(); return }
        do { try await play(queue, at: next % queue.count) } catch { self.error = error.localizedDescription }
    }
    func previous() async {
        if elapsed > 3 { seek(0); return }
        do { try await play(queue, at: max(0, index - 1)) } catch { self.error = error.localizedDescription }
    }
    func resume() {
        guard let t = current else { return }
        if t.duration > 0 && elapsed >= t.duration - 1 { seek(0) }
        do { try PlaybackAudioSession.activate(); error=""; player.play(); playing = true; updateNowPlaying() }
        catch { self.error=Self.failure(error,stage:"音频输出初始化失败"); playing=false }
    }
    func pause() { player.pause(); playing = false; updateNowPlaying(); saveQueue() }
    func stop() { token = UUID(); artworkTask?.cancel(); pause(); itemObserver=nil; player.replaceCurrentItem(with: nil); localURL = nil; queue = []; duration=0; artwork=nil; MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    func toggle() { playing ? pause() : resume() }
    func seek(_ seconds: Double) { player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600)); elapsed = max(0, seconds); updateNowPlaying() }
    private var historyKey: String {
        let bytes = Data(Credentials.load().identity.utf8)
        return "queue." + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private struct History: Codable { var tracks: [Track]; var index: Int; var elapsed: Double }
    private func saveQueue() {
        guard !queue.isEmpty, !IntegrationFixtureGuard.active else { return }
        if let data = try? JSONEncoder().encode(History(tracks: queue, index: index, elapsed: elapsed)) { UserDefaults.standard.set(data, forKey: historyKey) }
    }
    func restoreOrPlay() async throws {
        if current != nil { resume(); return }
        if let data = UserDefaults.standard.data(forKey: historyKey), let saved = try? JSONDecoder().decode(History.self, from: data), saved.tracks.indices.contains(saved.index) {
            try await play(saved.tracks, at: saved.index)
            if let t = current, t.kind != "radio" { seek(t.duration > 0 && saved.elapsed >= t.duration - 1 ? 0 : saved.elapsed) }
            return
        }
        let favorites = try await Library().favorites()
        try await play(favorites.isEmpty ? Library().random() : favorites)
    }
    private func updateNowPlaying() {
        guard let track = current else { return }
        var info:[String:Any] = [MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album, MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed, MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
        if let artwork { info[MPMediaItemPropertyArtwork]=MPMediaItemArtwork(boundsSize:artwork.size) { _ in artwork } }
        if track.kind == "radio" { info[MPNowPlayingInfoPropertyIsLiveStream]=true }
        MPNowPlayingInfoCenter.default().nowPlayingInfo=info
    }
    static func failure(_ error:Error,stage:String) -> String {
        let ns=error as NSError
        // NSError descriptions may contain authenticated stream URLs. Display the code only.
        return "\(stage)（\(ns.domain) \(ns.code)）。请检查网络、音频格式或服务器转码。"
    }
    func diagnosticSnapshot() -> [String:Any] {
        ["item_status":player.currentItem?.status.rawValue ?? -1,"time_control":player.timeControlStatus.rawValue,
         "elapsed":elapsed,"duration":duration,"playing":playing,"kind":current?.kind ?? "none",
         "tap_status":CMGetAudioEffectsStatus(),"tap_frames":CMGetAudioEffectsFrames(),"error":error]
    }
}

enum IntegrationFixtureGuard {
    static var active: Bool {
        #if DEBUG
        return IntegrationFixture.enabled
        #else
        return false
        #endif
    }
}
