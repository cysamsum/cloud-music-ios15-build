import Foundation
import AVFoundation
import MediaPlayer
import Combine
import UIKit
import CryptoKit

enum PlaybackClock {
    static func position(_ value: Double, duration: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(0, duration.isFinite && duration > 0 ? min(value, duration) : value)
    }
}

@MainActor final class MusicPlayer: ObservableObject {
    static let shared = MusicPlayer()
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var elapsed: Double = 0
    @Published var playing = false
    @Published var buffering = false
    private var artworkNetworkPaused = false {
        didSet {
            ArtworkNetworkState.shared.paused = artworkNetworkPaused
            if !artworkNetworkPaused { artworkWindowOpen = false; ArtworkNetworkState.shared.playbackKey = nil }
        }
    }
    private var artworkWindowOpen = false
    private var artworkRequest = UUID()
    @Published var duration: Double = 0
    @Published var effectsStatus = "播放后显示音效状态"
    @Published var cacheStatus = "歌曲播放时自动保存到已启用的离线缓存"
    @Published var cacheRevision = 0
    @Published var presentationRequest = 0
    @Published var error = ""
    @Published var repeatQueue = false
    @Published var shuffle = false
    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var playbackSourceDescription: String { progressive != nil && playingFromProgressive ? "边下边播缓冲" : localURL == nil ? (player.currentItem == nil ? "尚未准备音频" : "网络流") : prepared?.temporary == true ? "完整临时文件" : "本地离线缓存" }
    private let player = AVPlayer()
    private var streaming: CMStreamingPlayer?
    private var streamingProgressTask: Task<Void,Never>?
    private var streamingLastPosition: Double = 0
    private var outputPosition: Double {
        if let streaming { return streaming.state == 0 || streaming.state == 4 ? streamingLastPosition : streaming.position }
        return player.currentItem?.currentTime().seconds ?? elapsed
    }
    var lyricsPosition: Double {
        guard pendingPosition == nil, preparationTask == nil else { return elapsed }
        let value=outputPosition
        return value.isFinite ? PlaybackClock.position(value,duration:duration) : elapsed
    }
    private var outputState: AVPlayer.TimeControlStatus {
        guard let streaming else { return player.timeControlStatus }
        return streaming.state == 2 ? .playing : streaming.state == 1 ? .waitingToPlayAtSpecifiedRate : .paused
    }
    private func pauseOutput() { streaming?.pause(); player.pause() }
    private func playOutput() { if let streaming { streaming.resume() } else { player.play() } }
    private var observer: Any?
    private var token = UUID()
    private var itemObserver: NSKeyValueObservation?
    private var stateObserver: NSKeyValueObservation?
    private var notifications: [NSObjectProtocol] = []
    private var artworkTask: Task<Void,Never>?
    private var recoveryTask: Task<Void,Never>?
    private var stallTask: Task<Void,Never>?
    private var preparationTask: Task<(PreparedSong,Server),Error>?
    private var prefetchTask: Task<(PreparedSong,Server),Error>?
    private var prefetchKey: String?
    private var prefetchIdentity: String?
    private var progressive: ProgressiveSongBuffer?
    private var playingFromProgressive = false
    private var nextPreload: (key: String, identity: String, server: Server, handle: ProgressiveSongBuffer)?
    private var progressiveServer: Server?
    private var shuffleBag: [Int] = []
    private var prepared: PreparedSong?
    private var prefetched: (key: String, identity: String, song: PreparedSong, server: Server)?
    private var attemptedRoutes = Set<String>()
    private var wantedPlayback = false
    private var interruptedPlayback = false
    private var radioRetryCount = 0
    private var radioURL: URL?
    private var radioHealthySince: Date?
    private var pendingPosition: Double?
    private var restoreInFlight = false
    private var seekGeneration = UUID()
    private var artwork: UIImage?
    private var visible = UIApplication.shared.applicationState == .active
    private var lastCheckpoint = Date.distantPast
    private var lastDiagnosticSample = Date.distantPast
    private var lastTimelinePosition: Double?
    private(set) var localURL: URL?
    private(set) var sourceIdentity = ""
    #if DEBUG
    var debugCurrentItem: AVPlayerItem? { player.currentItem }
    var debugCurrentOutput: AnyObject? { if let streaming { return streaming }; return player.currentItem }
    var debugOutputPosition: Double { outputPosition }
    var debugPreparation: ((Track) async throws -> (PreparedSong,Server))?
    var debugProgressiveFactory: ((URL, Double, Int) -> ProgressiveSongBuffer)?
    #endif

    private init() {
        stateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _,_ in
            Task { @MainActor in
                guard let self, self.streaming == nil else { return }
                let status = self.player.timeControlStatus
                self.buffering = self.wantedPlayback && (self.preparationTask != nil || self.pendingPosition != nil || status == .waitingToPlayAtSpecifiedRate)
                self.playing = self.wantedPlayback && (self.buffering || status == .playing)
                PlaybackDiagnostics.shared.record("player_time_control",self.diagnosticSnapshot())
                self.monitorStall(); self.updateNowPlaying()
                self.updateArtworkWindow()
            }
        }
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, self.wantedPlayback, note.object as? AVPlayerItem === self.player.currentItem else { return }
                PlaybackDiagnostics.shared.record("item_ended",self.diagnosticSnapshot())
                if self.playingFromProgressive, let handle = self.progressive {
                    let actual = self.outputPosition
                    guard ProgressivePolicy.isNaturalEnd(complete: handle.completedSong != nil,
                        actual: actual, duration: handle.completedSong?.duration ?? self.duration) else {
                        self.progressiveBufferEnd(request: self.token); return
                    }
                }
                if self.current?.kind == "radio" { self.recoverRadio(reason:"stream_ended") }
                else { await self.next(reason:"natural_end") }
            }
        })
        for name in [AVPlayerItem.newAccessLogEntryNotification, AVPlayerItem.newErrorLogEntryNotification, AVPlayerItem.playbackStalledNotification, AVPlayerItem.failedToPlayToEndTimeNotification, AVPlayerItem.timeJumpedNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { [weak self] note in
                Task { @MainActor in
                    guard let self, note.object as? AVPlayerItem === self.player.currentItem else { return }
                    var fields = self.diagnosticSnapshot()
                    fields["notification"] = name.rawValue
                    if let failure = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error { fields.merge(PlaybackDiagnostics.failure(failure)) { _,new in new } }
                    if let event = self.player.currentItem?.errorLog()?.events.last { fields["stream_error_domain"] = event.errorDomain; fields["stream_error_status"] = event.errorStatusCode }
                    if let event = self.player.currentItem?.accessLog()?.events.last { fields["bytes_transferred"] = event.numberOfBytesTransferred; fields["stall_count"] = event.numberOfStalls }
                    PlaybackDiagnostics.shared.record("item_notification",fields)
                    if self.current?.kind == "radio", name == AVPlayerItem.failedToPlayToEndTimeNotification { self.recoverRadio(reason:"stream_failed") }
                    else if name == AVPlayerItem.playbackStalledNotification { self.monitorStall() }
                }
            })
        }
        notifications.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setVisible(false) }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setVisible(true) }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                PlaybackDiagnostics.shared.record("audio_interruption",["type":type ?? 0,"options":options,"wanted":self.wantedPlayback])
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.interruptedPlayback = self.wantedPlayback
                    self.pauseOutput(); self.playing = false
                    self.stallTask?.cancel(); self.recoveryTask?.cancel(); self.recoveryTask = nil
                    self.updateNowPlaying()
                } else {
                    let shouldResume = self.interruptedPlayback && self.wantedPlayback && options & AVAudioSession.InterruptionOptions.shouldResume.rawValue != 0
                    self.interruptedPlayback = false
                    if shouldResume { self.resume() }
                    else { self.pause() }
                }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            PlaybackDiagnostics.shared.record("audio_route_change",["reason":reason])
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        })
        let remote = MPRemoteCommandCenter.shared()
        remote.playCommand.addTarget { _ in Task { @MainActor in self.resume() }; return .success }
        remote.pauseCommand.addTarget { _ in Task { @MainActor in self.pause() }; return .success }
        remote.togglePlayPauseCommand.addTarget { _ in Task { @MainActor in self.toggle() }; return .success }
        remote.nextTrackCommand.addTarget { _ in Task { @MainActor in await self.next() }; return .success }
        remote.previousTrackCommand.addTarget { _ in Task { @MainActor in await self.previous() }; return .success }
        remote.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self.seek(event.positionTime) }; return .success
        }
    }
    private func clearObserver() {
        streamingProgressTask?.cancel(); streamingProgressTask = nil
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
    }
    private func observeProgress() {
        clearObserver()
        if streaming != nil {
            let request = token
            streamingProgressTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(self?.visible == false ? 30 : 1)) } catch { return }
                    guard let self, self.token == request, self.streaming != nil else { return }
                    self.readProgress(publish:self.visible)
                    if Date().timeIntervalSince(self.lastCheckpoint) >= 60 { self.savePosition() }
                }
            }
            return
        }
        guard let item = player.currentItem else { return }
        let request = token
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: visible ? 1 : 30, preferredTimescale: 600), queue: .main) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.token == request, self.player.currentItem === item else { return }
                self.readProgress(publish: self.visible)
                if Date().timeIntervalSince(self.lastCheckpoint) >= 60 { self.savePosition() }
            }
        }
    }
    private func setVisible(_ value: Bool) {
        visible = value; readProgress(publish: value); observeProgress()
        PlaybackDiagnostics.shared.record(value ? "foreground" : "background",diagnosticSnapshot())
        if !value { savePosition() }
    }
    private func readProgress(publish: Bool) {
        guard streaming != nil || player.currentItem != nil else { return }
        updateArtworkWindow()
        if current?.kind == "radio", player.timeControlStatus == .playing, !interruptedPlayback {
            if radioHealthySince == nil { radioHealthySince = Date() }
            if Date().timeIntervalSince(radioHealthySince!) >= 60 { radioRetryCount = 0 }
        } else { radioHealthySince = nil }
        let actual = outputPosition
        if streaming != nil, actual.isFinite { streamingLastPosition = actual }
        if pendingPosition == nil, !restoreInFlight, actual.isFinite {
            if let old = lastTimelinePosition, actual < old - 2 { PlaybackDiagnostics.shared.record("unexpected_backward_jump",diagnosticSnapshot().merging(["previous_elapsed":old]) { _,new in new }) }
            if duration > 0, actual > duration + 2, lastTimelinePosition == nil || (lastTimelinePosition ?? 0) <= duration + 2 { PlaybackDiagnostics.shared.record("time_exceeds_duration",diagnosticSnapshot()) }
            lastTimelinePosition = actual
        }
        if Date().timeIntervalSince(lastDiagnosticSample) >= 30 { lastDiagnosticSample = Date(); PlaybackDiagnostics.shared.record("playback_sample",diagnosticSnapshot()) }
        if current?.kind == "song", wantedPlayback, pendingPosition == nil, preparationTask == nil,
           ProgressivePolicy.canPreload(currentComplete: progressive == nil || progressive?.completedSong != nil,
               remaining: duration - (actual.isFinite ? actual : elapsed)),
           nextPreload == nil, let nextIndex = nextQueueIndex() {
            startNextPreload(at: nextIndex)
        }
        if publish {
            if let completed = progressive?.completedSong, completed.duration > 0 { duration = completed.duration }
            else if let prepared, prepared.duration > 0 { if abs(duration - prepared.duration) > 0.01 { duration = prepared.duration } }
            else if !playingFromProgressive, let value = player.currentItem?.duration.seconds, value.isFinite, value > 0, current?.kind != "radio" { duration = value }
            if pendingPosition == nil {
                let value = outputPosition
                if value.isFinite { elapsed = current?.kind == "radio" ? 0 : PlaybackClock.position(value, duration: duration) }
            }
            let status = CMGetAudioEffectsStatus() < 0 ? "当前输出格式未启用音效，保留原声播放" : CMGetAudioEffectsFrames() > 0 ? "音效处理已接入当前音频" : effectsStatus
            if status != effectsStatus { effectsStatus = status }
        }
    }
    func play(_ tracks: [Track], at selected: Int = 0, resumeAt: Double = 0) async throws {
        guard tracks.indices.contains(selected) else { throw MusicError("没有可以播放的音频") }
        try Task.checkCancellation()
        if preparationTask != nil, wantedPlayback, queue == tracks, index == selected, resumeAt == 0 {
            PlaybackDiagnostics.shared.record("duplicate_play_ignored",["request":token.uuidString])
            return
        }
        let track = tracks[selected], server = Credentials.load()
        let adopted = nextPreload.flatMap { $0.key == track.key && $0.identity == server.identity ? $0 : nil }
        if adopted == nil { nextPreload?.handle.cancel() }
        nextPreload = nil
        if tracks != queue { shuffleBag = [] }
        // Promote the same download, even if the next song has not finished yet.
        let promoted = prefetchKey == track.key && prefetchIdentity == server.identity ? prefetchTask : nil
        if promoted == nil { prefetchTask?.cancel() }
        prefetchTask = nil; prefetchKey = nil; prefetchIdentity = nil
        let buffered = prefetched.flatMap { $0.key == track.key && $0.identity == server.identity ? $0 : nil }
        let discarded = prefetched; prefetched = nil
        let request = UUID(); token = request
        let lease = PlaybackPreparationLease()
        defer { lease.end() }
        PlaybackDiagnostics.shared.record("play_request",["request":request.uuidString,"title":track.title,"artist":track.artist,"track_key":PlaybackDiagnostics.identity(track.key),"previous_track":current.map { PlaybackDiagnostics.identity($0.key) } ?? "none","kind":track.kind,"selected":selected,"queue_count":tracks.count,"resume_at":resumeAt,"cache_mb":UserDefaults.standard.integer(forKey:"cacheMB")])
        preparationTask?.cancel(); preparationTask = nil; prefetchTask?.cancel(); prefetchTask = nil
        recoveryTask?.cancel(); recoveryTask = nil; stallTask?.cancel(); artworkTask?.cancel()
        artworkTask = nil; artworkWindowOpen = false; ArtworkNetworkState.shared.playbackKey = nil
        seekGeneration = UUID(); pendingPosition = nil; restoreInFlight = false; lastTimelinePosition = nil
        progressive?.cancel(); progressive = nil; playingFromProgressive = false; progressiveServer = nil
        pauseOutput(); clearObserver(); itemObserver = nil; player.replaceCurrentItem(with: nil)
        streaming?.stop(); streaming = nil; streamingLastPosition = 0
        let old = prepared; prepared = nil; await SongBuffer.shared.release(old)
        if buffered == nil { await SongBuffer.shared.release(discarded?.song) }
        guard token == request else { throw CancellationError() }
        queue = tracks; index = selected; duration = track.kind == "radio" ? 0 : track.duration
        elapsed = PlaybackClock.position(resumeAt, duration: duration); error = ""; artwork = nil; localURL = nil
        radioURL = nil; radioRetryCount = 0; radioHealthySince = nil; interruptedPlayback = false
        attemptedRoutes = []; wantedPlayback = true; playing = true; buffering = true
        sourceIdentity = SHA256.hash(data: Data(server.identity.utf8)).map { String(format: "%02x", $0) }.joined()
        saveQueue(); updateNowPlaying()
        artworkNetworkPaused = true
        await ArtworkStore.shared.suspendForAudio(owner: request)
        guard token == request, wantedPlayback else {
            adopted?.handle.cancel()
            await ArtworkStore.shared.resumeAfterAudio(owner: request)
            if token == request { artworkNetworkPaused = false }
            throw CancellationError()
        }
        let task = Task<(PreparedSong,Server),Error> {
            if let buffered { return (buffered.song,buffered.server) }
            if let promoted {
                do {
                    let result = try await withTaskCancellationHandler(operation:{ try await promoted.value },onCancel:{ promoted.cancel() })
                    PlaybackDiagnostics.shared.record("prefetch_promoted",["request":request.uuidString])
                    return result
                } catch {
                    if OperationCancellation.contains(error) { throw error }
                    PlaybackDiagnostics.shared.record("prefetch_promotion_failed",PlaybackDiagnostics.failure(error))
                }
            }
            #if DEBUG
            if let debugPreparation { return try await debugPreparation(track) }
            if IntegrationFixture.enabled { return try await Library().preparedSong(track) }
            #endif
            if track.kind == "song" {
                return try await progressivePrepare(track, server: server, request: request, adopted: adopted.map { ($0.handle, $0.server) })
            }
            let source = try await Library().playbackSource(track)
            return (PreparedSong(url: source.url, duration: track.duration, temporary: false), source.server)
        }
        preparationTask = task
        lease.start { task.cancel() }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled, token == request, wantedPlayback else { await SongBuffer.shared.release(result.0); throw CancellationError() }
            preparationTask = nil; prepared = result.0; localURL = playingFromProgressive ? nil : result.0.url.isFileURL ? result.0.url : nil
            PlaybackDiagnostics.shared.record("source_prepared",["request":request.uuidString,"local":!playingFromProgressive && result.0.url.isFileURL,"temporary":result.0.temporary,"duration":result.0.duration,"endpoint_id":PlaybackDiagnostics.identity(result.1.identity)])
            if track.kind != "radio", result.0.duration > 0 { duration = result.0.duration }
            elapsed = PlaybackClock.position(resumeAt, duration: duration)
            attemptedRoutes.insert(result.1.address)
            try PlaybackAudioSession.activate(); EqualizerSettings.shared.apply()
            if playingFromProgressive, let handle = progressive, resumeAt <= 0 {
                installStreaming(handle, track:track, request:request)
            } else {
                // Restoring a saved position waits for a complete finite file.
                // AVPlayer's tested local-file seek never reopens a live transcode.
                if progressive != nil { playingFromProgressive = false; localURL = result.0.url }
                try await installItem(url: result.0.url, track: track, server: result.1, position: elapsed, request: request)
            }
            guard token == request else { throw CancellationError() }
            if !playingFromProgressive || progressive?.completedSong != nil {
                await ArtworkStore.shared.resumeAfterAudio(owner: request)
                if token == request {
                    artworkNetworkPaused = false
                    startArtwork(track: track, server: result.1, request: request)
                }
            }
            presentationRequest += 1; updateNowPlaying(); saveQueue()
            prefetchNext(request: request, server: server)
        } catch {
            adopted?.handle.cancel()
            PlaybackDiagnostics.shared.record("play_request_failed",PlaybackDiagnostics.failure(error).merging(["request":request.uuidString,"still_current":token == request]) { _,new in new })
            if token == request {
                artworkNetworkPaused = false
                await ArtworkStore.shared.resumeAfterAudio(owner: request)
                guard token == request else { throw error }
                progressive?.cancel(); progressive = nil; playingFromProgressive = false
                preparationTask = nil; wantedPlayback = false; pauseOutput(); playing = false; buffering = false
                if lease.expired { self.error = "后台准备音频时间不足，请回到应用点击播放重试" }
                else if !OperationCancellation.contains(error) { report(error) }
            }
            throw error
        }
    }
    private func prepareSong(_ track: Track, server: Server, protect: URL?, request: UUID) async throws -> (PreparedSong,Server) {
        #if DEBUG
        if IntegrationFixture.enabled { return try await Library().preparedSong(track) }
        #endif
        if await AudioCache.shared.limit > 0, let local = try await AudioCache.shared.playable(track, server: server) {
            PlaybackDiagnostics.shared.record("cache_hit",["request":request.uuidString,"track_key":PlaybackDiagnostics.identity(track.key),"duration":local.duration])
            if token == request { cacheStatus = "正在使用已缓存的歌曲" }
            return (PreparedSong(url: local.url, duration: local.duration, temporary: false), server)
        }
        let result = try await Library().preparedSong(track)
        do {
            try Task.checkCancellation()
            if let local = try await AudioCache.shared.retainComplete(result.audio, track: track, server: server, protect: protect) {
                if token == request { cacheStatus = "歌曲已自动保存到离线缓存"; cacheRevision += 1 }
                return (PreparedSong(url: local, duration: result.audio.duration, temporary: false), result.server)
            }
            if token == request { cacheStatus = "离线缓存已关闭，仅保留当前播放和下一首临时缓冲" }
        } catch {
            PlaybackDiagnostics.shared.record("automatic_cache_failed",PlaybackDiagnostics.failure(error).merging(["request":request.uuidString,"cache_limit":await AudioCache.shared.limit,"cache_usage":await AudioCache.shared.usage()]) { _,new in new })
            if OperationCancellation.contains(error) { throw error }
            if token == request { cacheStatus = (error as? MusicError)?.message ?? "离线缓存写入失败，本次使用临时缓冲" }
        }
        return result
    }
    private func nextQueueIndex() -> Int? {
        guard !queue.isEmpty else { return nil }
        if shuffle, queue.count > 1 {
            if shuffleBag.isEmpty { shuffleBag = queue.indices.filter { $0 != index }.shuffled() }
            return shuffleBag.first
        }
        return queue.indices.contains(index + 1) ? index + 1 : (repeatQueue ? 0 : nil)
    }
    private func startNextPreload(at nextIndex: Int) {
        guard queue.indices.contains(nextIndex), nextPreload == nil,
              progressive == nil || progressive?.completedSong != nil else { return }
        let track = queue[nextIndex], endpoint = progressiveServer ?? Credentials.load()
        guard track.kind == "song" else { return }
        do {
            let handle = try makeProgressive(track, endpoint: endpoint)
            nextPreload = (track.key, Credentials.load().identity, endpoint, handle)
            handle.start()
            PlaybackDiagnostics.shared.record("next_preload_started", ["request":token.uuidString,"track_key":PlaybackDiagnostics.identity(track.key),"lead_seconds":ProgressivePolicy.preloadLead])
        } catch { PlaybackDiagnostics.shared.record("next_preload_failed", PlaybackDiagnostics.failure(error)) }
    }
    private func prefetchNext(request: UUID, server: Server) {
        // Production preloading is driven by remaining playback time and is only
        // allowed after the current transfer completes. Preserve the test hook.
        #if DEBUG
        guard let debugPreparation, !shuffle, queue.indices.contains(index + 1), queue[index + 1].kind == "song" else { return }
        let next = queue[index + 1]
        prefetchKey = next.key; prefetchIdentity = server.identity
        prefetchTask = Task { try await debugPreparation(next) }
        #endif
    }
    private func progressivePrepare(_ track: Track, server: Server, request: UUID,
                                    adopted: (ProgressiveSongBuffer, Server)? = nil) async throws -> (PreparedSong, Server) {
        if await AudioCache.shared.limit > 0, let local = try await AudioCache.shared.playable(track, server: server) {
            adopted?.0.cancel()
            try Task.checkCancellation()
            guard token == request else { throw CancellationError() }
            cacheStatus = "正在使用已缓存的歌曲"
            return (PreparedSong(url: local.url, duration: local.duration, temporary: false), server)
        }
        var endpoint = adopted?.1 ?? server
        var candidate = adopted?.0
        while true {
            try Task.checkCancellation()
            guard token == request, wantedPlayback else { candidate?.cancel(); throw CancellationError() }
            let handle = try candidate ?? makeProgressive(track, endpoint: endpoint)
            candidate = nil
            progressive = handle; progressiveServer = endpoint; playingFromProgressive = true
            attemptedRoutes.insert(endpoint.address)
            handle.observe(complete: { [weak self, weak handle] song in
                Task { @MainActor in
                    guard let self, let handle, self.token == request, self.progressive === handle else { return }
                    await self.progressiveCompleted(song, request: request)
                }
            }, failed: { [weak self, weak handle] failure in
                Task { @MainActor in
                    guard let self, let handle, self.token == request, self.progressive === handle else { return }
                    PlaybackDiagnostics.shared.record("progressive_transport_failed",PlaybackDiagnostics.failure(failure))
                    self.monitorStall()
                }
            })
            do {
                try await handle.waitPreRoll()
                if elapsed > 0 {
                    while handle.completedSong == nil {
                        if let failure = handle.failure { throw failure }
                        try await Task.sleep(for:.milliseconds(100))
                    }
                }
                try Task.checkCancellation()
                guard token == request, wantedPlayback else { throw CancellationError() }
                PlaybackDiagnostics.shared.record("progressive_preroll",["request":request.uuidString,"bytes":handle.progress.bytes,"pre_roll_bytes":handle.preRollBytes])
                return (PreparedSong(url: handle.fileURL, duration: handle.completedSong?.duration ?? track.duration, temporary: false), endpoint)
            } catch {
                handle.cancel()
                guard token == request else { throw CancellationError() }
                progressive = nil; playingFromProgressive = false
                if OperationCancellation.contains(error) { throw error }
                guard Credentials.loadConfiguration().automaticFailover, ServerRetry.allowed(error),
                      let next = Credentials.loadConfiguration().endpoints.first(where: { $0.configured && !attemptedRoutes.contains($0.address) }) else { throw error }
                endpoint = next
            }
        }
    }
    private func makeProgressive(_ track: Track, endpoint: Server) throws -> ProgressiveSongBuffer {
        let url = try Library(server: endpoint).stream(track)
        let bitRate = UserDefaults.standard.integer(forKey: "streamBitRate")
        #if DEBUG
        if let factory = debugProgressiveFactory { return factory(url, track.duration, bitRate) }
        #endif
        return ProgressiveSongBuffer(url: url, expectedDuration: track.duration, bitRateKbps: bitRate)
    }
    private func progressiveCompleted(_ song: PreparedSong, request: UUID) async {
        guard token == request, playingFromProgressive else { return }
        await ArtworkStore.shared.resumeAfterAudio(owner: request)
        guard token == request else { return }
        artworkNetworkPaused = false
        if let track = current, let server = progressiveServer { startArtwork(track: track, server: server, request: request) }
        // Keep the same StreamingKit source and decoder at download completion.
        if song.duration > 0 { duration = song.duration }
        if streaming != nil, let target = pendingPosition { seekStreaming(target) }
        if await AudioCache.shared.limit > 0, let track = current, let server = progressiveServer {
            do {
                if try await AudioCache.shared.retainComplete(song, track: track, server: server, protect: localURL) != nil,
                   token == request { cacheStatus = "歌曲已自动保存到离线缓存"; cacheRevision += 1 }
            } catch { PlaybackDiagnostics.shared.record("automatic_cache_failed",PlaybackDiagnostics.failure(error)) }
        }
    }
    private func progressiveBufferEnd(request: UUID) {
        guard token == request, wantedPlayback else { return }
        PlaybackDiagnostics.shared.record("premature_end_blocked", diagnosticSnapshot())
        // A transport/parser failure must leave this song selected. Never advance
        // the playlist, restart at zero, or silently discard buffered audio.
        let failure = progressive?.failure
        let owner = token
        Task { await ArtworkStore.shared.resumeAfterAudio(owner: owner) }
        artworkNetworkPaused = false
        pause()
        error = failure.map { Self.failure($0, stage: "串流中断") } ?? "音频提前结束，已保留当前歌曲与位置，请点击播放重试"
    }

    private func installStreaming(_ handle: ProgressiveSongBuffer, track: Track, request: UUID) {
        let output = CMStreamingPlayer()
        streaming = output; streamingLastPosition = 0
        output.onState = { [weak self, weak output] state in
            Task { @MainActor in
                guard let self, let output, self.token == request, self.streaming === output else { return }
                if !self.wantedPlayback || self.interruptedPlayback { output.pause() }
                self.buffering = self.wantedPlayback && (state == 1 || self.pendingPosition != nil)
                self.playing = self.wantedPlayback && (self.buffering || state == 2)
                self.readProgress(publish:self.visible)
                PlaybackDiagnostics.shared.record("streamingkit_state",self.diagnosticSnapshot())
                self.updateArtworkWindow(); self.updateNowPlaying()
            }
        }
        output.onFinish = { [weak self, weak output] natural, position in
            Task { @MainActor in
                guard let self, let output, self.token == request, self.streaming === output, natural else { return }
                self.streamingLastPosition = position; self.elapsed = PlaybackClock.position(position,duration:self.duration)
                PlaybackDiagnostics.shared.record("streamingkit_end",self.diagnosticSnapshot())
                guard self.wantedPlayback else { return }
                if ProgressivePolicy.isNaturalEnd(complete:handle.completedSong != nil,actual:position,duration:handle.completedSong?.duration ?? self.duration) {
                    await self.next(reason:"natural_end")
                } else { self.progressiveBufferEnd(request:request) }
            }
        }
        output.onError = { [weak self, weak output] code in
            Task { @MainActor in
                guard let self, let output, self.token == request, self.streaming === output else { return }
                self.streamingLastPosition = max(self.streamingLastPosition,output.position)
                self.handleFailure(NSError(domain:"StreamingKit",code:code))
            }
        }
        PlaybackDiagnostics.shared.record("install_streamingkit",["request":request.uuidString,"position":0,"duration":track.duration])
        output.play(handle.streamingSource,identifier:request.uuidString)
        effectsStatus = "StreamingKit 音效已接入"
        observeProgress()
    }
    private func seekStreaming(_ position: Double) {
        guard let output = streaming, let handle = progressive else { return }
        let target = PlaybackClock.position(position,duration:duration)
        if !handle.streamingSource.supportsSeek {
            pendingPosition = target; output.pause(); buffering = wantedPlayback
            PlaybackDiagnostics.shared.record("streamingkit_seek_waiting_for_complete",["target":target])
            return
        }
        output.seek(target); streamingLastPosition = target; elapsed = target
        pendingPosition = nil; restoreInFlight = false; lastTimelinePosition = nil
        if wantedPlayback && !interruptedPlayback { output.resume() }
        else { output.pause() }
        PlaybackDiagnostics.shared.record("streamingkit_seek",["target":target])
    }
    private func installItem(url: URL, track: Track, server: Server, position: Double, request: UUID) async throws {
        seekGeneration = UUID(); restoreInFlight = false; lastTimelinePosition = nil
        PlaybackDiagnostics.shared.record("install_item",["request":request.uuidString,"local":url.isFileURL,"position":position,"kind":track.kind])
        pendingPosition = track.kind != "radio" && position > 0 ? position : nil
        if track.kind == "radio" { radioURL = url; radioHealthySince = nil }
        let asset = AVURLAsset(url: url, options: url.isFileURL ? [AVURLAssetPreferPreciseDurationAndTimingKey: true] : nil)
        let item = AVPlayerItem(asset: asset)
        if playingFromProgressive { item.preferredForwardBufferDuration = 12 }
        effectsStatus = await PlaybackAudioEffects.attach(to: item, radio: track.kind == "radio") ? "等待音频输出" : "音效初始化失败，保留原声播放"
        try Task.checkCancellation()
        guard token == request, wantedPlayback else { throw CancellationError() }
        itemObserver = item.observe(\.status, options: [.new,.initial]) { [weak self] item,_ in
            Task { @MainActor in
                guard let self, self.token == request, self.player.currentItem === item else { return }
                var fields = self.diagnosticSnapshot(); if let error = item.error { fields.merge(PlaybackDiagnostics.failure(error)) { _,new in new } }
                PlaybackDiagnostics.shared.record("item_status",fields)
                if item.status == .failed { self.handleFailure(item.error ?? MusicError("服务器没有返回可播放音频")) }
                else if item.status == .readyToPlay { self.startArtwork(track: track, server: server, request: request) }
                if item.status == .readyToPlay, let target = self.pendingPosition { self.finishResume(item: item, position: target, request: request) }
            }
        }
        clearObserver(); player.replaceCurrentItem(with: item); observeProgress()
        if pendingPosition == nil, wantedPlayback { playOutput(); playing = true }
        else if item.status == .readyToPlay, let pendingPosition { finishResume(item: item, position: pendingPosition, request: request) }
        monitorStall()
    }
    private func finishResume(item: AVPlayerItem, position: Double, request: UUID) {
        guard !restoreInFlight else { return }
        restoreInFlight = true
        let seekID = seekGeneration, target = PlaybackClock.position(position, duration: duration)
        PlaybackDiagnostics.shared.record("seek_started",["request":request.uuidString,"seek_id":seekID.uuidString,"requested":position,"target":target,"before":item.currentTime().seconds,"local":localURL != nil])
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.token == request, self.seekGeneration == seekID, self.player.currentItem === item else { return }
                self.restoreInFlight = false; self.pendingPosition = nil; self.lastTimelinePosition = nil
                PlaybackDiagnostics.shared.record("seek_completed",self.diagnosticSnapshot().merging(["finished":finished,"target":target,"actual":item.currentTime().seconds,"seek_id":seekID.uuidString]) { _,new in new })
                if finished {
                    self.elapsed = PlaybackClock.position(item.currentTime().seconds, duration: self.duration)
                    if self.wantedPlayback { self.playOutput(); self.playing = true }
                } else {
                    self.error = "播放位置恢复失败，已暂停，避免从头播放"; self.wantedPlayback = false; self.pauseOutput(); self.playing = false
                }
                self.buffering = false; self.monitorStall(); self.updateNowPlaying(); self.savePosition()
            }
        }
    }
    private func startArtwork(track: Track, server: Server, request: UUID) {
        guard artworkTask == nil else { return }
        let identity = UUID(); artworkRequest = identity
        artworkTask = Task {
            defer { if artworkRequest == identity { artworkTask = nil } }
            let result = await ArtworkStore.shared.load(track, server: server, online: UserDefaults.standard.object(forKey: "autoAlbumCover") as? Bool ?? true, playback: true)
            guard !Task.isCancelled, token == request else { return }
            artwork = result?.image; updateNowPlaying()
        }
    }
    private func updateArtworkWindow() {
        guard playingFromProgressive, artworkNetworkPaused, let handle = progressive,
              let track = current else { return }
        let ahead = streaming?.bufferedSeconds ?? player.currentItem.map { progressiveBufferedAhead($0) } ?? 0
        let allowed = wantedPlayback && !interruptedPlayback && outputState == .playing &&
            handle.usefulIdle < 3 && (ahead >= 12 || (artworkWindowOpen && ahead > 6))
        guard allowed != artworkWindowOpen else { return }
        artworkWindowOpen = allowed
        let request = token, server = progressiveServer ?? Credentials.load()
        if !allowed { artworkTask?.cancel() }
        Task {
            await ArtworkStore.shared.allowPlaybackCover(owner: request, key: allowed ? track.key : nil)
            guard token == request, artworkWindowOpen == allowed, artworkNetworkPaused else { return }
            ArtworkNetworkState.shared.playbackKey = allowed ? track.key : nil
            PlaybackDiagnostics.shared.record("playback_cover_window", ["allowed":allowed,"buffered_ahead":ahead,"track_id":PlaybackDiagnostics.identity(track.key)])
            if allowed {
                // A readyToPlay cover lookup may still be returning its earlier
                // "audio owns network" result. Replace that lookup explicitly.
                artworkTask?.cancel(); artworkTask = nil
                startArtwork(track: track, server: server, request: request)
            }
        }
    }
    private func monitorStall() {
        stallTask?.cancel(); stallTask = nil
        if streaming != nil { return } // StreamingKit owns decoded-buffer rebuffering.
        if playingFromProgressive {
            monitorProgressiveBuffer()
            return
        }
        guard wantedPlayback, !interruptedPlayback, !playingFromProgressive, localURL == nil, preparationTask == nil,
              current?.kind == "radio" || Credentials.loadConfiguration().automaticFailover,
              let item = player.currentItem, player.timeControlStatus == .waitingToPlayAtSpecifiedRate || pendingPosition != nil else { return }
        let request = token
        stallTask = Task { [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, let item, self.token == request, self.wantedPlayback, self.player.currentItem === item,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate || self.pendingPosition != nil else { return }
            self.handleFailure(URLError(.timedOut))
        }
    }
    private func progressiveBufferedAhead(_ item: AVPlayerItem) -> Double {
        let position = item.currentTime().seconds
        guard position.isFinite else { return 0 }
        return item.loadedTimeRanges.reduce(0) { ahead, value in
            let range = value.timeRangeValue
            let start = range.start.seconds, end = CMTimeRangeGetEnd(range).seconds
            guard start.isFinite, end.isFinite, start <= position + 0.1, end > position else { return ahead }
            return max(ahead, end - position)
        }
    }
    private func monitorProgressiveBuffer() {
        guard wantedPlayback, !interruptedPlayback, preparationTask == nil, pendingPosition == nil,
              let handle = progressive, let item = player.currentItem,
              player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        let request = token
        // AVPlayer's automatic HTTP heuristic may wait for a minute of audio
        // after an underrun. Use decoded time ranges, not bitrate estimates, to
        // resume the SAME item once a bounded amount of real audio is ready.
        stallTask = Task { [weak self, weak item, weak handle] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, let item, let handle, self.token == request,
                      self.progressive === handle, self.player.currentItem === item,
                      self.wantedPlayback, !self.interruptedPlayback,
                      self.pendingPosition == nil, !self.restoreInFlight else { return }
                if self.player.timeControlStatus == .playing { return }
                let ahead = self.progressiveBufferedAhead(item)
                let complete = handle.completedSong != nil
                let remaining = (handle.completedSong?.duration ?? self.duration) - item.currentTime().seconds
                let failed = handle.failure != nil
                if item.status == .readyToPlay,
                   ProgressivePolicy.canResume(bufferedAhead: ahead, remaining: remaining, complete: complete) || (failed && ahead > 0.15) {
                    PlaybackDiagnostics.shared.record("progressive_resume_buffer_ready", self.diagnosticSnapshot().merging(["buffered_ahead":ahead]) { _,new in new })
                    self.player.playImmediately(atRate: 1)
                    self.updateNowPlaying()
                } else if failed {
                    self.progressiveBufferEnd(request: request)
                    return
                }
            }
        }
    }
    private func recoverRadio(reason: String) {
        guard current?.kind == "radio", wantedPlayback, !interruptedPlayback, recoveryTask == nil,
              let track = current, let url = radioURL else { return }
        guard radioRetryCount < 6 else {
            error = "电台连接多次中断，请检查网络后点击播放重试"
            pause(); return
        }
        radioRetryCount += 1
        let attempt = radioRetryCount, request = token
        let delay = [1,2,4,8,15,30][attempt - 1]
        radioHealthySince = nil; stallTask?.cancel(); pauseOutput()
        buffering = true; playing = true; error = "电台断流，正在重新连接…"
        PlaybackDiagnostics.shared.record("radio_reconnect_scheduled",["reason":reason,"attempt":attempt,"delay":delay])
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.token == request { self.recoveryTask = nil } }
            do {
                try await Task.sleep(for: .seconds(delay))
                guard self.token == request, self.wantedPlayback, !self.interruptedPlayback else { return }
                try PlaybackAudioSession.activate()
                try await self.installItem(url:url,track:track,server:Credentials.load(),position:0,request:request)
                self.error = ""; self.updateNowPlaying()
                PlaybackDiagnostics.shared.record("radio_reconnect_installed",["attempt":attempt])
            } catch {
                guard self.token == request, !OperationCancellation.contains(error) else { return }
                self.error = Self.failure(error,stage:"电台重连失败")
                self.pause()
            }
        }
    }
    private func handleFailure(_ failure: Error) {
        PlaybackDiagnostics.shared.record("failure_handler",diagnosticSnapshot().merging(PlaybackDiagnostics.failure(failure)) { _,new in new })
        guard !OperationCancellation.contains(failure), recoveryTask == nil else { return }
        if current?.kind == "radio" { recoverRadio(reason:"item_failure"); return }
        if progressive != nil, wantedPlayback { progressiveBufferEnd(request: token); return }
        guard wantedPlayback, localURL == nil, Credentials.loadConfiguration().automaticFailover, ServerRetry.allowed(failure), let track = current else {
            error = Self.failure(failure, stage: "播放失败"); wantedPlayback = false; pauseOutput(); playing = false; buffering = false; return
        }
        let request = token, actual = outputPosition
        let position = track.kind == "radio" ? 0 : PlaybackClock.position(pendingPosition ?? actual, duration: duration)
        error = "正在切换备用服务器…"; buffering = true
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.token == request { self.recoveryTask = nil } }
            do {
                let source = try await Library().playbackSource(track, excluding: self.attemptedRoutes)
                guard !Task.isCancelled, self.token == request, self.wantedPlayback else { return }
                self.attemptedRoutes.insert(source.server.address); self.pauseOutput(); self.elapsed = position
                try await self.installItem(url: source.url, track: track, server: Credentials.load(), position: position, request: request)
                self.error = ""; self.updateNowPlaying()
            } catch {
                guard self.token == request, !OperationCancellation.contains(error) else { return }
                self.error = Self.failure(error, stage: "备用服务器也无法播放"); self.wantedPlayback = false
                self.playing = false; self.buffering = false; self.pauseOutput()
            }
        }
    }
    func report(_ failure: Error) { if !OperationCancellation.contains(failure) { error = Self.failure(failure, stage: "播放失败") } }
    func insert(_ tracks: [Track], next: Bool) async throws {
        if current == nil { try await play(tracks); return }
        queue.insert(contentsOf: tracks, at: next ? min(index + 1, queue.count) : queue.count)
        nextPreload?.handle.cancel(); nextPreload = nil; shuffleBag = []
        prefetchTask?.cancel(); let old = prefetched; prefetched = nil; await SongBuffer.shared.release(old?.song)
        prefetchNext(request: token, server: Credentials.load()); saveQueue()
    }
    func next(reason: String = "user_or_shortcut") async {
        PlaybackDiagnostics.shared.record("next_requested",diagnosticSnapshot().merging(["reason":reason]) { _,new in new })
        guard !queue.isEmpty else { return }
        var next = index + 1
        if shuffle, queue.count > 1 {
            if shuffleBag.isEmpty { shuffleBag = queue.indices.filter { $0 != index }.shuffled() }
            if !shuffleBag.isEmpty { next = shuffleBag.removeFirst() }
        }
        if next >= queue.count && !repeatQueue { pause(); return }
        do { try await play(queue, at: next % queue.count) } catch { report(error) }
    }
    func previous() async {
        PlaybackDiagnostics.shared.record("previous_requested",diagnosticSnapshot())
        if elapsed > 3 { seek(0); return }
        do { try await play(queue, at: max(0, index - 1)) } catch { report(error) }
    }
    func resume() {
        PlaybackDiagnostics.shared.record("resume_requested",diagnosticSnapshot())
        guard current != nil else { return }
        if (streaming == nil && player.currentItem == nil) || player.currentItem?.status == .failed || progressive?.failure != nil || (playingFromProgressive && !error.isEmpty) {
            let tracks = queue, selected = index, position = elapsed
            Task { do { try await play(tracks, at: selected, resumeAt: position) } catch { report(error) } }; return
        }
        wantedPlayback = true
        if pendingPosition != nil { buffering = true }
        if current?.kind == "radio", radioURL != nil {
            radioRetryCount = 0
            recoverRadio(reason:"resume_requested")
            return
        }
        if duration > 0 && elapsed >= duration - 0.1 { seek(0) }
        do { try PlaybackAudioSession.activate(); error = ""; if pendingPosition == nil { playOutput() }; playing = true; updateNowPlaying(); monitorStall() }
        catch { report(error); playing = false }
    }
    func pause() {
        PlaybackDiagnostics.shared.record("pause_requested",diagnosticSnapshot())
        interruptedPlayback = false; wantedPlayback = false; preparationTask?.cancel(); prefetchTask?.cancel(); stallTask?.cancel(); recoveryTask?.cancel(); recoveryTask = nil
        prefetchTask = nil; prefetchKey = nil; prefetchIdentity = nil
        pauseOutput(); readProgress(publish: true); playing = false; buffering = false; updateNowPlaying(); saveQueue()
        nextPreload?.handle.cancel(); nextPreload = nil
        // A cancelled prefetch must never be promoted after resuming.
    }
    func stop() {
        let owner = token
        Task { await ArtworkStore.shared.resumeAfterAudio(owner: owner) }
        artworkNetworkPaused = false
        pause(); prefetchTask = nil; prefetchKey = nil; prefetchIdentity = nil; token = UUID(); seekGeneration = UUID(); pendingPosition = nil; restoreInFlight = false
        artworkTask?.cancel(); clearObserver(); itemObserver = nil; player.replaceCurrentItem(with: nil)
        streaming?.stop(); streaming = nil; streamingLastPosition = 0
        progressive?.cancel(); progressive = nil; playingFromProgressive = false; nextPreload?.handle.cancel(); nextPreload = nil; progressiveServer = nil
        let old = prepared, next = prefetched?.song; prepared = nil; prefetched = nil; preparationTask = nil
        Task { await SongBuffer.shared.release(old); await SongBuffer.shared.release(next) }
        localURL = nil; queue = []; elapsed = 0; duration = 0; artwork = nil; MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        error = ""
    }
    func toggle() { playing ? pause() : resume() }
    func seek(_ seconds: Double) {
        PlaybackDiagnostics.shared.record("seek_requested",diagnosticSnapshot().merging(["requested":seconds]) { _,new in new })
        if streaming != nil, current?.kind != "radio" { seekStreaming(seconds); updateNowPlaying(); return }
        guard current?.kind != "radio", let item = player.currentItem else { return }
        let target = PlaybackClock.position(seconds, duration: duration)
        elapsed = target; seekGeneration = UUID(); restoreInFlight = false; pendingPosition = target; lastTimelinePosition = nil
        item.cancelPendingSeeks()
        if item.status == .readyToPlay { finishResume(item: item, position: target, request: token) }
        updateNowPlaying()
    }
    private var historyKey: String { "queue." + SHA256.hash(data: Data(Credentials.load().identity.utf8)).map { String(format: "%02x", $0) }.joined() }
    private struct History: Codable { var tracks: [Track]; var index: Int; var elapsed: Double }
    private func saveQueue() {
        guard !queue.isEmpty, !IntegrationFixtureGuard.active else { return }
        if let data = try? JSONEncoder().encode(History(tracks: queue, index: index, elapsed: elapsed)) { UserDefaults.standard.set(data, forKey: historyKey) }
        savePosition()
    }
    private func savePosition() {
        guard !queue.isEmpty, !IntegrationFixtureGuard.active else { return }
        let value = pendingPosition ?? outputPosition
        UserDefaults.standard.set(PlaybackClock.position(value, duration: duration), forKey: historyKey + ".position")
        lastCheckpoint = Date()
    }
    func restoreOrPlay() async throws {
        if current != nil { resume(); return }
        if let data = UserDefaults.standard.data(forKey: historyKey), let saved = try? JSONDecoder().decode(History.self, from: data), saved.tracks.indices.contains(saved.index) {
            let track = saved.tracks[saved.index]
            let stored = UserDefaults.standard.object(forKey: historyKey + ".position") as? Double ?? saved.elapsed
            let position = track.kind == "radio" || track.duration > 0 && stored >= track.duration - 1 ? 0 : stored
            try await play(saved.tracks, at: saved.index, resumeAt: position); return
        }
        let favorites = try await Library().favorites(); try await play(favorites.isEmpty ? Library().random() : favorites)
    }
    private func updateNowPlaying() {
        guard let track = current else { return }
        let actual = pendingPosition ?? outputPosition
        var info: [String:Any] = [MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album, MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: track.kind == "radio" ? 0 : PlaybackClock.position(actual, duration: duration),
            MPNowPlayingInfoPropertyPlaybackRate: wantedPlayback && outputState == .playing ? 1.0 : 0.0]
        if let artwork { info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork } }
        if track.kind == "radio" { info[MPNowPlayingInfoPropertyIsLiveStream] = true }
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = track.kind != "radio" && duration > 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    static func failure(_ error: Error, stage: String) -> String {
        if let value = error as? MusicError { return value.message }
        let ns = error as NSError
        return "\(stage)（\(ns.domain) \(ns.code)）。请检查网络、音频格式或服务器转码。"
    }
    func diagnosticSnapshot() -> [String:Any] {
        let item = player.currentItem
        var fields: [String:Any] = ["request":token.uuidString,"program_build":RuntimeBuild.tag,"title":current?.title ?? "", "track_key":current.map { PlaybackDiagnostics.identity($0.key) } ?? "none",
         "source_mode":localURL == nil ? (item == nil ? "none" : "network_stream") : prepared?.temporary == true ? "temporary_file" : "offline_cache",
         "item_status": item?.status.rawValue ?? -1, "time_control": outputState.rawValue,
         "elapsed": elapsed, "item_elapsed": outputPosition, "duration": duration,
         "playing": playing, "kind": current?.kind ?? "none", "local_buffer": localURL != nil,
         "progress_interval": visible ? 1 : 30, "tap_status": CMGetAudioEffectsStatus(), "tap_frames": CMGetAudioEffectsFrames(), "error": error,
         "queue_index":index,"queue_count":queue.count,"wanted_playback":wantedPlayback,"player_rate":outputState == .playing ? 1 : 0,"restore_in_flight":restoreInFlight,"cache_mb":UserDefaults.standard.integer(forKey:"cacheMB")]
        fields["radio_retry_count"] = radioRetryCount
        fields["progressive_bytes"] = progressive?.progress.bytes ?? 0
        fields["playing_from_progressive"] = playingFromProgressive
        fields["progressive_complete"] = progressive?.completedSong != nil
        fields["playback_engine"] = streaming == nil ? "AVPlayer" : "StreamingKit"
        fields["streamingkit_state"] = streaming?.state ?? -1
        fields["reader_offset"] = progressive?.streamingSource.position ?? 0
        fields["reader_total_bytes"] = progressive?.streamingSource.totalBytesRead ?? 0
        fields["download_idle_seconds"] = progressive?.progress.idle ?? 0
        fields["download_useful_idle_seconds"] = progressive?.usefulIdle ?? 0
        fields["waiting_reason"] = player.reasonForWaitingToPlay?.rawValue ?? ""
        fields["buffered_ahead"] = streaming?.bufferedSeconds ?? item.map { progressiveBufferedAhead($0) } ?? 0
        fields["source_mode"] = streaming != nil ? "streamingkit_growing_file" : playingFromProgressive ? "growing_http_buffer" : fields["source_mode"]
        fields["audio_interrupted"] = interruptedPlayback
        fields["thermal_state"] = ProcessInfo.processInfo.thermalState.rawValue
        fields["low_power_mode"] = ProcessInfo.processInfo.isLowPowerModeEnabled
        fields["item_duration"] = streaming != nil ? duration : item?.duration.seconds ?? 0
        fields["seekable_ranges"] = item?.seekableTimeRanges.map { ["start":$0.timeRangeValue.start.seconds,"duration":$0.timeRangeValue.duration.seconds] } ?? []
        fields["loaded_ranges"] = item?.loadedTimeRanges.map { ["start":$0.timeRangeValue.start.seconds,"duration":$0.timeRangeValue.duration.seconds] } ?? []
        if let pendingPosition { fields["pending_seek"] = pendingPosition }
        if let url = localURL { fields["file_id"] = PlaybackDiagnostics.identity(url.lastPathComponent); fields["file_exists"] = FileManager.default.fileExists(atPath:url.path); fields["file_bytes"] = (try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0 }
        return fields
    }
    #if DEBUG
    func debugResumeLocal(_ url: URL, track: Track, position: Double) async throws {
        stop(); token = UUID(); wantedPlayback = true; queue = [track]; index = 0; elapsed = position; duration = track.duration; localURL = url
        prepared = PreparedSong(url: url, duration: track.duration, temporary: false)
        try PlaybackAudioSession.activate(); try await installItem(url: url, track: track, server: Credentials.load(), position: position, request: token)
    }
    func debugSetVisible(_ value: Bool) { setVisible(value) }
    #endif
}
