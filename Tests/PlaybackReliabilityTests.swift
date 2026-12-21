import XCTest
import AVFoundation
import Network
@testable import CloudMusicAI

private final class AudioHTTPFixture: @unchecked Sendable {
    private let listener: NWListener
    private let work = DispatchQueue(label: "cloudmusic.buffer.test")
    let data: Data
    let declaredLength: Int
    let responseDelay: Double
    init(data: Data, declaredLength: Int? = nil, responseDelay: Double = 0) throws {
        self.responseDelay = responseDelay
        self.data = data; self.declaredLength = declaredLength ?? data.count
        listener = try NWListener(using: .tcp, on: .any)
    }
    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.work)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _,_,_,_ in
                let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(self.declaredLength)\r\nConnection: close\r\n\r\n"
                self.work.asyncAfter(deadline:.now()+self.responseDelay) {
                    connection.send(content:Data(header.utf8)+self.data,completion:.contentProcessed { _ in connection.cancel() })
                }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: "http://127.0.0.1:\(self.listener.port!.rawValue)/song")!)
                case .failed(let error): self.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: work)
        }
    }
    func stop() { listener.cancel() }
}

final class PlaybackReliabilityTests: XCTestCase {
    @MainActor func testLyricsPositionReadsOutputClockWithoutWaitingForCoarseUIProgress() async throws {
        let player=MusicPlayer.shared,url=try IntegrationFixture.audio(seconds:64)
        player.stop();player.shuffle=false
        defer { player.stop();player.debugPreparation=nil }
        player.debugPreparation={ _ in (PreparedSong(url:url,duration:64,temporary:false),Server()) }
        try await player.play([Track(["id":"lyrics-clock","duration":64])])
        for _ in 0..<160 {
            if player.debugOutputPosition > 0.1 { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertGreaterThan(player.debugOutputPosition,0.1)
        player.pause();try await Task.sleep(for:.milliseconds(50))
        let actual=player.debugOutputPosition
        player.elapsed=actual+4
        XCTAssertEqual(player.lyricsPosition,actual,accuracy:0.05)
        XCTAssertGreaterThan(abs(player.lyricsPosition-player.elapsed),3)
    }
    @MainActor func testUnfinishedNextSongDownloadIsPromotedWithoutRestart() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop(); player.shuffle = false
        defer { player.stop(); player.debugPreparation = nil }
        var secondStarts = 0
        player.debugPreparation = { track in
            if track.id == "second" { secondStarts += 1; try await Task.sleep(for:.milliseconds(600)) }
            return (PreparedSong(url:url,duration:64,temporary:false),Server())
        }
        let tracks = [Track(["id":"first","duration":64]),Track(["id":"second","duration":64])]
        try await player.play(tracks)
        for _ in 0..<50 {
            if secondStarts > 0 { break }; try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(secondStarts,1)
        await player.next()
        XCTAssertEqual(secondStarts,1,"Changing tracks must adopt, not cancel and restart, an unfinished prefetch")
        XCTAssertEqual(player.current?.id,"second")
        XCTAssertTrue(player.playing)
        XCTAssertTrue(player.error.isEmpty)
    }
    @MainActor func testPauseDoesNotLeaveCancelledPrefetchToPoisonNextSong() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop(); player.shuffle = false
        defer { player.stop(); player.debugPreparation = nil }
        var secondStarts = 0
        player.debugPreparation = { track in
            if track.id == "second" { secondStarts += 1; try await Task.sleep(for:.milliseconds(300)) }
            return (PreparedSong(url:url,duration:64,temporary:false),Server())
        }
        try await player.play([Track(["id":"first","duration":64]),Track(["id":"second","duration":64])])
        for _ in 0..<50 {
            if secondStarts > 0 { break }; try await Task.sleep(for:.milliseconds(10))
        }
        player.pause(); player.resume()
        await player.next()
        XCTAssertEqual(player.current?.id,"second")
        XCTAssertTrue(player.playing); XCTAssertTrue(player.error.isEmpty)
        XCTAssertEqual(secondStarts,2)
    }
    @MainActor func testRepeatedTapDoesNotRestartCurrentPreparation() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        var starts = 0
        player.debugPreparation = { _ in
            starts += 1; try await Task.sleep(for:.milliseconds(300))
            return (PreparedSong(url:url,duration:64,temporary:false),Server())
        }
        let tracks = [Track(["id":"duplicate","duration":64])]
        let first = Task { try await player.play(tracks) }
        for _ in 0..<50 {
            if starts > 0 { break }; try await Task.sleep(for:.milliseconds(10))
        }
        try await player.play(tracks)
        try await first.value
        XCTAssertEqual(starts,1); XCTAssertTrue(player.playing)
    }
    func testSilentHTTPConnectionTimesOutAndDoesNotLeaveBufferFiles() async throws {
        let fixture = try AudioHTTPFixture(data:Data(contentsOf:IntegrationFixture.audio(seconds:4)),responseDelay:2)
        defer { fixture.stop() }
        let url = try await fixture.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:folder) }
        let buffer = SongBuffer(directory:folder,idleTimeout:0.25,totalTimeout:2)
        let start = Date()
        do { _ = try await buffer.prepare(url,expectedDuration:4); XCTFail("Silent connection must not spin indefinitely") }
        catch { XCTAssertEqual((error as NSError).code,NSURLErrorTimedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start),1.5)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:folder.path).isEmpty)
    }
    @MainActor func testRadioEndReconnectsInsteadOfAdvancingSingleItemQueue() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        player.repeatQueue = false
        player.debugPreparation = { _ in (PreparedSong(url:url,duration:0,temporary:false),Server()) }
        try await player.play([Track(["id":"radio-end"],kind:"radio")])
        let original = try XCTUnwrap(player.debugCurrentItem)
        NotificationCenter.default.post(name:.AVPlayerItemDidPlayToEndTime,object:original)
        for _ in 0..<150 {
            if player.debugCurrentItem !== original { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        XCTAssertFalse(player.debugCurrentItem === original)
        XCTAssertEqual(player.current?.id,"radio-end")
        XCTAssertEqual(player.diagnosticSnapshot()["wanted_playback"] as? Bool,true)
        XCTAssertEqual(player.diagnosticSnapshot()["radio_retry_count"] as? Int,1)
    }
    @MainActor func testManualPauseCancelsScheduledRadioReconnect() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        player.debugPreparation = { _ in (PreparedSong(url:url,duration:0,temporary:false),Server()) }
        try await player.play([Track(["id":"radio-pause"],kind:"radio")])
        let original = try XCTUnwrap(player.debugCurrentItem)
        NotificationCenter.default.post(name:.AVPlayerItemDidPlayToEndTime,object:original)
        for _ in 0..<30 {
            if player.diagnosticSnapshot()["radio_retry_count"] as? Int == 1 { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(player.diagnosticSnapshot()["radio_retry_count"] as? Int,1)
        player.pause()
        try await Task.sleep(for:.milliseconds(1300))
        XCTAssertTrue(player.debugCurrentItem === original)
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.diagnosticSnapshot()["wanted_playback"] as? Bool,false)
    }
    @MainActor func testSystemInterruptionResumesOnlyWhenAllowedAndNotManuallyPaused() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds:64)
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        player.debugPreparation = { _ in (PreparedSong(url:url,duration:0,temporary:false),Server()) }
        try await player.play([Track(["id":"radio-interruption"],kind:"radio")])
        // A prepared AVPlayerItem can still be waiting for simulator audio output.
        // Exercise interruptions after real playback starts, then await recovery.
        for _ in 0..<160 {
            if player.playing && player.diagnosticSnapshot()["time_control"] as? Int == 2 { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertEqual(player.diagnosticSnapshot()["time_control"] as? Int,2,"\(player.diagnosticSnapshot())")
        func interruption(_ type:AVAudioSession.InterruptionType) {
            NotificationCenter.default.post(name:AVAudioSession.interruptionNotification,object:nil,userInfo:[AVAudioSessionInterruptionTypeKey:type.rawValue,AVAudioSessionInterruptionOptionKey:AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        }
        interruption(.began); try await Task.sleep(for:.milliseconds(100))
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.diagnosticSnapshot()["wanted_playback"] as? Bool,true)
        interruption(.ended)
        for _ in 0..<160 {
            if player.playing { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertTrue(player.playing,"\(player.diagnosticSnapshot())")
        interruption(.began); try await Task.sleep(for:.milliseconds(100))
        player.pause(); interruption(.ended)
        for _ in 0..<10 {
            try await Task.sleep(for:.milliseconds(50))
            XCTAssertFalse(player.playing)
        }
        XCTAssertEqual(player.diagnosticSnapshot()["wanted_playback"] as? Bool,false)
    }
    @MainActor func testCancellingCurrentPreparationClearsBufferingWithoutShowingAnError() async throws {
        let player = MusicPlayer.shared
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        player.debugPreparation = { _ in
            try await Task.sleep(for: .seconds(30))
            return (PreparedSong(url: try IntegrationFixture.audio(), duration: 2, temporary: false), Server())
        }
        let work = Task { try await player.play([Track(["id":"cancel-current", "duration":2])]) }
        for _ in 0..<100 {
            if player.buffering { break }; try await Task.sleep(for:.milliseconds(10))
        }
        work.cancel()
        do { try await work.value; XCTFail("Cancelled preparation returned success") }
        catch { XCTAssertTrue(OperationCancellation.contains(error)) }
        XCTAssertFalse(player.buffering); XCTAssertFalse(player.playing); XCTAssertTrue(player.error.isEmpty)
    }
    func testCancellationIsNotNetworkFailureOrAUserFacingPlaybackError() {
        for error in [CancellationError() as Error, URLError(.cancelled), NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: URLError(.cancelled)])] {
            XCTAssertTrue(OperationCancellation.contains(error)); XCTAssertFalse(ServerRetry.allowed(error))
        }
        XCTAssertFalse(OperationCancellation.contains(URLError(.timedOut)))
    }
    func testFiniteSongClockDoesNotAcceptAccumulatedPreviousTracksOrInvalidTimes() {
        XCTAssertEqual(PlaybackClock.position(753, duration: 266), 266)
        XCTAssertEqual(PlaybackClock.position(.infinity, duration: 266), 0)
        XCTAssertEqual(PlaybackClock.position(.nan, duration: 266), 0)
        XCTAssertEqual(PlaybackClock.position(-10, duration: 266), 0)
        XCTAssertEqual(PlaybackClock.position(80, duration: 266), 80)
    }
    func testCompleteSongValidationRejectsTruncationRepeatsAndOversizedBuffers() throws {
        try SongBuffer.validateSize(4096, expected: 4096)
        try SongBuffer.validateSize(4096, expected: -1)
        XCTAssertThrowsError(try SongBuffer.validateSize(2048, expected: 4096))
        XCTAssertThrowsError(try SongBuffer.validateSize(0, expected: -1))
        XCTAssertThrowsError(try SongBuffer.validateSize(SongBuffer.fileLimit + 1, expected: -1))
        try SongBuffer.validateDuration(266.03, expected: 266)
        XCTAssertThrowsError(try SongBuffer.validateDuration(120, expected: 266))
        XCTAssertThrowsError(try SongBuffer.validateDuration(798, expected: 266))
    }
    func testBackgroundLyricsJobsStayCancelledAfterReturningToForeground() {
        let activity = LyricsActivity(), old = activity.ticket()
        XCTAssertTrue(activity.allows(old))
        activity.set(false); XCTAssertFalse(activity.allows(old))
        activity.set(true); XCTAssertFalse(activity.allows(old))
        XCTAssertTrue(activity.allows(activity.ticket()))
    }
    func testFlatEqualizerCanBypassTheWholeAudioBuffer() throws {
        let dsp = try XCTUnwrap(CMEQCreate(48000, 2)); defer { CMEQDestroy(dsp) }
        let flat = [Float](repeating: 0, count: 10)
        CMEQConfigure(dsp, false, flat, 0); XCTAssertTrue(CMEQIsBypassed(dsp))
        CMEQConfigure(dsp, true, flat, 0); XCTAssertTrue(CMEQIsBypassed(dsp))
        CMEQConfigure(dsp, false, flat, 3); XCTAssertFalse(CMEQIsBypassed(dsp))
        CMEQConfigure(dsp, true, [6,0,0,0,0,0,0,0,0,0], 0); XCTAssertFalse(CMEQIsBypassed(dsp))
    }
    func testHTTPTransferFinishesAndBufferIsRemovedAfterUse() async throws {
        let fixture = try AudioHTTPFixture(data: Data(contentsOf: IntegrationFixture.audio(seconds: 4)))
        defer { fixture.stop() }
        let url = try await fixture.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = SongBuffer(directory: folder)
        let song = try await buffer.prepare(url, expectedDuration: 4)
        XCTAssertTrue(song.temporary); XCTAssertTrue(song.url.isFileURL)
        XCTAssertEqual(song.duration, 4, accuracy: 0.1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: song.url.path))
        await buffer.release(song)
        XCTAssertFalse(FileManager.default.fileExists(atPath: song.url.path))
    }
    func testTruncatedHTTPAudioNeverBecomesPlayableBuffer() async throws {
        let data = try Data(contentsOf: IntegrationFixture.audio(seconds: 4))
        let fixture = try AudioHTTPFixture(data: Data(data.prefix(1024)), declaredLength: data.count)
        defer { fixture.stop() }
        let url = try await fixture.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = SongBuffer(directory: folder)
        do { _ = try await buffer.prepare(url, expectedDuration: 4); XCTFail("Truncated transfer accepted") } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
    @MainActor func testSupersededPlaybackCannotPublishCancellationOrPreviousElapsedTime() async throws {
        let player = MusicPlayer.shared, url = try IntegrationFixture.audio(seconds: 64)
        player.stop()
        defer { player.stop(); player.debugPreparation = nil }
        let old = Track(["id": "old", "title": "旧曲", "duration": 64])
        let new = Track(["id": "new", "title": "新曲", "duration": 64])
        player.debugPreparation = { track in
            if track.id == "old" { try await Task.sleep(for: .seconds(30)) }
            return (PreparedSong(url: url, duration: 64, temporary: false), Server())
        }
        let first = Task { try await player.play([old], resumeAt: 35) }
        for _ in 0..<100 {
            if player.current?.id == "old" { break }; try await Task.sleep(for: .milliseconds(10))
        }
        try await player.play([new])
        do { try await first.value; XCTFail("Old request should have been cancelled") }
        catch { XCTAssertTrue(OperationCancellation.contains(error)); player.report(error) }
        XCTAssertEqual(player.current?.id, "new"); XCTAssertTrue(player.error.isEmpty)
        XCTAssertLessThan(player.elapsed, 2)
        player.debugSetVisible(false)
        XCTAssertEqual(player.diagnosticSnapshot()["progress_interval"] as? Int, 30)
        player.debugSetVisible(true)
        XCTAssertEqual(player.diagnosticSnapshot()["progress_interval"] as? Int, 1)
        player.pause(); player.seek(22)
        for _ in 0..<100 {
            let time = player.diagnosticSnapshot()["item_elapsed"] as? Double ?? 0
            if abs(time - 22) < 0.2 { break }; try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(player.diagnosticSnapshot()["item_elapsed"] as? Double ?? 0, 22, accuracy: 0.2)
        XCTAssertFalse(player.playing)
    }
}
