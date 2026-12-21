import XCTest
import Network
import AVFoundation
@testable import CloudMusicAI

private final class ChunkedAudioFixture: @unchecked Sendable {
    private let listener: NWListener
    private let work = DispatchQueue(label: "cloudmusic.progressive.test")
    private var connections: [NWConnection] = []
    private var starts = 0
    var requests: Int { work.sync { starts } }
    let chunks: [Data]
    let gap: Double
    let chunked: Bool
    let responseDelay: Double
    let mime: String
    let firstRequestSilent: Bool
    init(chunks: [Data], gap: Double, chunked: Bool = true, responseDelay: Double = 0, mime: String = "audio/wav", firstRequestSilent: Bool = false) throws {
        self.firstRequestSilent = firstRequestSilent
        self.mime = mime
        self.chunks = chunks; self.gap = gap; self.chunked = chunked; self.responseDelay = responseDelay
        listener = try NWListener(using: .tcp, on: .any)
    }
    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.starts += 1; self.connections.append(connection)
            connection.start(queue: self.work)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _,_,_,_ in
                if self.firstRequestSilent && self.starts == 1 { return }
                let framing = self.chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(self.chunks.reduce(0) { $0 + $1.count })"
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(self.mime)\r\n\(framing)\r\nConnection: close\r\n\r\n"
                var index = 0
                func sendNext() {
                    if index == self.chunks.count {
                        connection.send(content: self.chunked ? Data("0\r\n\r\n".utf8) : Data(), completion: .contentProcessed { _ in connection.cancel() }); return
                    }
                    let data = self.chunks[index]; index += 1
                    let body = self.chunked ? Data(String(data.count, radix: 16).utf8) + Data("\r\n".utf8) + data + Data("\r\n".utf8) : data
                    connection.send(content: (index == 1 ? Data(header.utf8) : Data()) + body, completion: .contentProcessed { _ in
                        self.work.asyncAfter(deadline: .now() + self.gap, execute: sendNext)
                    })
                }
                self.work.asyncAfter(deadline: .now() + self.responseDelay, execute: sendNext)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.listener.stateUpdateHandler = nil; continuation.resume(returning: URL(string: "http://127.0.0.1:\(self.listener.port!.rawValue)/song")!)
                case .failed(let error): self.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: work)
        }
    }
    func stop() { work.sync { listener.cancel(); connections.forEach { $0.cancel() }; connections = [] } }
}

final class ProgressiveBufferTests: XCTestCase {
    @MainActor func testStreamingKitPauseResumeAndUnknownLengthSeekPreserveTheSelectedSong() async throws {
        let defaults=UserDefaults.standard, player=MusicPlayer.shared
        let keys=["streamBitRate","cacheMB","autoAlbumCover"], previous=["streamBitRate","cacheMB","autoAlbumCover"].map { defaults.object(forKey:$0) }
        defaults.set(64,forKey:keys[0]); defaults.set(0,forKey:keys[1]); defaults.set(false,forKey:keys[2])
        player.stop(); player.shuffle=false; player.repeatQueue=false
        defer {
            player.stop()
            for (key,value) in zip(keys,previous) {
                if let value { defaults.set(value,forKey:key) } else { defaults.removeObject(forKey:key) }
            }
        }
        let file=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"silence-24s",withExtension:"mp3"))
        let audio=try Data(contentsOf:file)
        let fixture=try ChunkedAudioFixture(chunks:[Data(audio.prefix(96_044)),Data(audio.dropFirst(96_044))],gap:4,mime:"audio/mpeg")
        defer { fixture.stop() }
        var track=Track(["id":"seek-transcode","duration":24]); track.directURL=try await fixture.start().absoluteString
        try await player.play([track])
        let output=try XCTUnwrap(player.debugCurrentOutput)
        for _ in 0..<40 { if player.debugOutputPosition>=1 { break }; try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertGreaterThan(player.debugOutputPosition,0.9)
        player.pause(); let paused=player.debugOutputPosition
        try await Task.sleep(for:.seconds(1))
        XCTAssertEqual(player.debugOutputPosition,paused,accuracy:0.1)
        player.resume()
        for _ in 0..<30 { if player.debugOutputPosition>paused+0.5 { break }; try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertGreaterThan(player.debugOutputPosition,paused+0.4)
        XCTAssertEqual(player.diagnosticSnapshot()["progressive_complete"] as? Bool,false)
        player.seek(17)
        XCTAssertEqual(player.diagnosticSnapshot()["pending_seek"] as? Double,17)
        for _ in 0..<120 { if player.debugOutputPosition>17.5 { break }; try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertGreaterThan(player.debugOutputPosition,17.4,"Deferred seek must resume from the target after the real length arrives")
        XCTAssertLessThan(player.debugOutputPosition,20)
        XCTAssertTrue(player.debugCurrentOutput === output)
        XCTAssertEqual(fixture.requests,1)
        XCTAssertEqual(player.index,0)
        XCTAssertTrue(player.error.isEmpty,player.error)
        for _ in 0..<100 { if !player.playing && player.debugOutputPosition>23.8 { break }; try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertFalse(player.playing,"Seeking must still reach one natural end")
        XCTAssertGreaterThan(player.debugOutputPosition,23.8)
        XCTAssertLessThan(player.debugOutputPosition,24.5,"EOF after seeking must use the same clock as normal playback")
        XCTAssertTrue(player.error.isEmpty,player.error)
    }
    @MainActor func testUnknownLengthMP3EndsOnceWithStreamingKitWithoutReopeningTheBeginning() async throws {
        let defaults=UserDefaults.standard
        let keys=["streamBitRate","cacheMB","autoAlbumCover"]
        let previous=keys.map { defaults.object(forKey:$0) }
        defaults.set(64,forKey:keys[0]); defaults.set(0,forKey:keys[1]); defaults.set(false,forKey:keys[2])
        let player=MusicPlayer.shared; player.stop(); player.shuffle=false; player.repeatQueue=false
        defer {
            player.stop()
            for (key,value) in zip(keys,previous) {
                if let value { defaults.set(value,forKey:key) } else { defaults.removeObject(forKey:key) }
            }
        }
        let file=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"silence-24s",withExtension:"mp3"))
        let audio=try Data(contentsOf:file)
        let fixture=try ChunkedAudioFixture(chunks:[audio],gap:0.3,mime:"audio/mpeg")
        defer { fixture.stop() }
        var track=Track(["id":"finite-transcode","duration":24]); track.directURL=try await fixture.start().absoluteString
        try await player.play([track])
        let output=try XCTUnwrap(player.debugCurrentOutput)
        XCTAssertEqual(player.diagnosticSnapshot()["playback_engine"] as? String,"StreamingKit")
        var previousPosition=0.0
        for _ in 0..<400 {
            let position=player.debugOutputPosition
            XCTAssertGreaterThanOrEqual(position+0.1,previousPosition,"Decoded playback must not silently restart")
            previousPosition=position
            if !player.playing && position>=23.8 { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertFalse(player.playing,"A finite transcode must end instead of looping as a live stream")
        XCTAssertGreaterThan(player.debugOutputPosition,23.8)
        XCTAssertLessThan(player.debugOutputPosition,24.5)
        XCTAssertEqual(fixture.requests,1)
        XCTAssertTrue(player.debugCurrentOutput === output)
        XCTAssertTrue(player.error.isEmpty,player.error)
        XCTAssertGreaterThan(CMGetAudioEffectsFrames(),UInt64(22*44_100))
        XCTAssertEqual(player.diagnosticSnapshot()["reader_total_bytes"] as? Int64,Int64(audio.count),"Each compressed byte must be consumed only once, without replaying the beginning")
    }
    func testPreRollAndPreloadNeverCompeteWithCurrentTransfer() {
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 320), 480_000)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 64), 96_000)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 128), 192_000)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 4, bitRateKbps: 128), 65_536)
        XCTAssertFalse(ProgressivePolicy.canPreload(currentComplete: false, remaining: 10))
        XCTAssertFalse(ProgressivePolicy.canPreload(currentComplete: true, remaining: 60))
        XCTAssertTrue(ProgressivePolicy.canPreload(currentComplete: true, remaining: 25))
    }
    func testOnlyACompleteSongAtItsRealEndCanAdvanceTheQueue() {
        XCTAssertFalse(ProgressivePolicy.isNaturalEnd(complete: false, actual: 12.12, duration: 205))
        XCTAssertFalse(ProgressivePolicy.isNaturalEnd(complete: true, actual: 12.12, duration: 205))
        XCTAssertFalse(ProgressivePolicy.isNaturalEnd(complete: false, actual: 205, duration: 205))
        XCTAssertTrue(ProgressivePolicy.isNaturalEnd(complete: true, actual: 205, duration: 205))
    }
    func testRebufferUsesEightSecondsOrTheCompleteTailInsteadOfWaitingForMostOfTheSong() {
        XCTAssertFalse(ProgressivePolicy.canResume(bufferedAhead: 0, remaining: 175, complete: false))
        XCTAssertFalse(ProgressivePolicy.canResume(bufferedAhead: 7.9, remaining: 175, complete: false))
        XCTAssertTrue(ProgressivePolicy.canResume(bufferedAhead: 8, remaining: 175, complete: false))
        XCTAssertFalse(ProgressivePolicy.canResume(bufferedAhead: 2, remaining: 3, complete: true))
        XCTAssertTrue(ProgressivePolicy.canResume(bufferedAhead: 2.9, remaining: 3, complete: true))
        XCTAssertFalse(ProgressivePolicy.canResume(bufferedAhead: .nan, remaining: 3, complete: true))
    }
    @MainActor func testKnownLengthLongSongResumesBeforeTheRestOfTheDownloadAndHonoursPause() async throws {
        let defaults = UserDefaults.standard
        let keys = ["streamBitRate", "cacheMB", "autoAlbumCover"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defaults.set(64, forKey: keys[0]); defaults.set(0, forKey: keys[1]); defaults.set(false, forKey: keys[2])
        let player = MusicPlayer.shared; player.stop(); player.shuffle = false
        defer {
            player.stop()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let mp3 = try XCTUnwrap(Bundle(for: ProgressiveBufferTests.self).url(forResource: "silence-180s", withExtension: "mp3"))
        let audio = try Data(contentsOf: mp3)
        // Six seconds initially, then twelve seconds at t=9. The remaining
        // 162 seconds do not arrive until t=18. Reproduce a known-length song
        // that has enough buffered audio but AVPlayer predicts another stall.
        let fixture = try ChunkedAudioFixture(chunks: [Data(audio.prefix(96_044)), audio.subdata(in: 96_044..<288_044), Data(audio.dropFirst(288_044))], gap: 9, chunked: false, mime: "audio/mpeg")
        defer { fixture.stop() }
        var track = Track(["id":"long-slow-current", "duration":180])
        track.directURL = try await fixture.start().absoluteString
        let next = Track(["id":"must-not-advance", "streamUrl":"http://127.0.0.1:1/unused"], kind: "radio")
        let started = Date()
        try await player.play([track,next])
        let item = try XCTUnwrap(player.debugCurrentOutput)
        var stalled = false
        while Date().timeIntervalSince(started) < 15 {
            if player.buffering, player.debugOutputPosition > 4 { stalled = true }
            if player.debugOutputPosition >= 8 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(stalled, "Fixture must exercise an actual underrun")
        XCTAssertGreaterThanOrEqual(player.debugOutputPosition, 8, "Must resume from the twelve-second refill before t=18")
        XCTAssertEqual(player.diagnosticSnapshot()["progressive_complete"] as? Bool, false)
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentOutput === item)
        XCTAssertEqual(fixture.requests, 1); XCTAssertTrue(player.error.isEmpty, player.error)
        player.pause()
        let paused = player.debugOutputPosition
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(player.debugOutputPosition, paused, accuracy: 0.15)
        XCTAssertFalse(player.playing); XCTAssertFalse(player.buffering)
    }
    @MainActor func testExhaustedFailedDownloadStopsSpinnerAndPreservesSongAndPosition() async throws {
        let defaults = UserDefaults.standard
        let keys = ["streamBitRate", "cacheMB", "autoAlbumCover"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defaults.set(64, forKey: keys[0]); defaults.set(0, forKey: keys[1]); defaults.set(false, forKey: keys[2])
        let player = MusicPlayer.shared; player.stop(); player.shuffle = false
        player.debugProgressiveFactory = { url, duration, rate in
            ProgressiveSongBuffer(url: url, expectedDuration: duration, bitRateKbps: rate, totalTimeout: 5)
        }
        defer {
            player.stop(); player.debugProgressiveFactory = nil
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let mp3 = try XCTUnwrap(Bundle(for: ProgressiveBufferTests.self).url(forResource: "silence-180s", withExtension: "mp3"))
        let audio = try Data(contentsOf: mp3)
        let fixture = try ChunkedAudioFixture(chunks: [Data(audio.prefix(96_044)), Data(audio.dropFirst(96_044))], gap: 30, chunked: false, mime: "audio/mpeg")
        defer { fixture.stop() }
        var track = Track(["id":"failed-current", "duration":180])
        track.directURL = try await fixture.start().absoluteString
        let next = Track(["id":"must-not-advance", "streamUrl":"http://127.0.0.1:1/unused"], kind: "radio")
        try await player.play([track,next])
        let item = try XCTUnwrap(player.debugCurrentOutput)
        for _ in 0..<140 { if !player.error.isEmpty { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(player.error.isEmpty, "Terminal download failure must become a visible error")
        XCTAssertFalse(player.buffering); XCTAssertFalse(player.playing)
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentOutput === item)
        XCTAssertGreaterThan(player.debugOutputPosition, 4)
        XCTAssertLessThan(player.debugOutputPosition, 7)
        XCTAssertEqual(fixture.requests, 1)
    }
    @MainActor func testPlaybackCoverWindowOpensBeforeDownloadCompletionAndClosesOnPause() async throws {
        let defaults = UserDefaults.standard
        let keys = ["streamBitRate", "cacheMB", "autoAlbumCover"]
        let previous = keys.map { defaults.object(forKey: $0) }
        defaults.set(64, forKey: keys[0]); defaults.set(0, forKey: keys[1]); defaults.set(false, forKey: keys[2])
        let player = MusicPlayer.shared; player.stop(); player.shuffle = false
        defer {
            player.stop()
            for (key, value) in zip(keys, previous) {
                if let value { defaults.set(value, forKey:key) } else { defaults.removeObject(forKey:key) }
            }
        }
        let mp3 = try XCTUnwrap(Bundle(for:ProgressiveBufferTests.self).url(forResource:"silence-180s",withExtension:"mp3"))
        let audio = try Data(contentsOf:mp3)
        let fixture = try ChunkedAudioFixture(chunks:[Data(audio.prefix(384_000)),Data(audio.dropFirst(384_000))],gap:10,chunked:false,mime:"audio/mpeg")
        defer { fixture.stop() }
        var track = Track(["id":"buffered-cover","duration":180])
        track.directURL = try await fixture.start().absoluteString
        try await player.play([track])
        for _ in 0..<40 { if ArtworkNetworkState.shared.playbackKey == track.key { break }; try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertEqual(ArtworkNetworkState.shared.playbackKey,track.key)
        XCTAssertTrue(ArtworkNetworkState.shared.paused,"List requests must remain suspended")
        XCTAssertEqual(player.diagnosticSnapshot()["progressive_complete"] as? Bool,false)
        player.pause()
        for _ in 0..<10 { if ArtworkNetworkState.shared.playbackKey == nil { break }; try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertNil(ArtworkNetworkState.shared.playbackKey)
    }
    func testUnknownContentLengthDoesNotCompleteOrValidateTheFirstChunk() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try ChunkedAudioFixture(chunks: [Data(audio.prefix(240_000)), Data(audio.dropFirst(240_000))], gap: 0.6)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(buffer.completedSong); XCTAssertNil(buffer.failure); XCTAssertFalse(buffer.isFinished)
        XCTAssertEqual(buffer.progress.bytes, 240_000)
        var probe = URLRequest(url: try await buffer.playbackURL())
        probe.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        let (probeBytes, probeResponse) = try await URLSession.shared.data(for: probe)
        XCTAssertEqual(probeBytes, Data(audio.prefix(2)))
        XCTAssertEqual((probeResponse as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((probeResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 0-1/*")
        for _ in 0..<100 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(buffer.failure); XCTAssertNotNil(buffer.completedSong)
        XCTAssertEqual(buffer.progress.bytes, Int64(audio.count))
        XCTAssertEqual(try Data(contentsOf: buffer.fileURL), audio)
        XCTAssertEqual(fixture.requests, 1)
    }
    func testLoopbackReadersWaitForFutureBytesAndReceiveExactlyTheWholeStream() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try ChunkedAudioFixture(chunks: [Data(audio.prefix(240_000)), Data(audio.dropFirst(240_000))], gap: 0.5)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        let local = try await buffer.playbackURL()
        async let a = URLSession.shared.data(from: local)
        async let b = URLSession.shared.data(from: local)
        let (one,two) = try await (a,b)
        XCTAssertEqual(one.0, audio); XCTAssertEqual(two.0, audio)
        XCTAssertEqual(fixture.requests, 1)
    }
    func testKnownLengthLocalRangeReturnsOnlyRequestedBytes() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try ChunkedAudioFixture(chunks: [audio], gap: 0.1, chunked: false)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        var request = URLRequest(url: try await buffer.playbackURL())
        request.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (data,response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(data, audio.subdata(in: 100..<200))
    }
    func testSilentConnectionTimesOutAndCancellationAlwaysReleasesPreRoll() async throws {
        let fixture = try ChunkedAudioFixture(chunks: [Data(repeating: 1,count: 240_000)], gap: 0.5, responseDelay: 2)
        defer { fixture.stop() }
        let url = try await fixture.start()
        let buffer = ProgressiveSongBuffer(url: url, expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.25, totalTimeout: 0.6)
        do { try await buffer.waitPreRoll(); XCTFail("Silent connection must time out") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        let cancelled = ProgressiveSongBuffer(url: url, expectedDuration: 20, bitRateKbps: 128)
        let waiter = Task { try await cancelled.waitPreRoll() }
        waiter.cancel()
        do { try await waiter.value; XCTFail("Cancellation must throw") }
        catch { XCTAssertTrue(OperationCancellation.contains(error)) }
        cancelled.cancel()
    }
    func testIdleWatchdogReconnectsInsteadOfFailingBeforeRetry() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try ChunkedAudioFixture(chunks: [audio], gap: 0.05, chunked: false, firstRequestSilent: true)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.3, totalTimeout: 10)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        XCTAssertEqual(fixture.requests, 2)
        for _ in 0..<100 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(buffer.completedSong); XCTAssertNil(buffer.failure)
        XCTAssertEqual(try Data(contentsOf: buffer.fileURL), audio)
    }
    @MainActor func testRealPlayerWaitsThroughAnUnderRunWithoutChangingItemOrAdvancingQueue() async throws {
        let defaults = UserDefaults.standard
        let oldRate = defaults.object(forKey: "streamBitRate"), oldCache = defaults.object(forKey: "cacheMB"), oldCover = defaults.object(forKey: "autoAlbumCover")
        defaults.set(64, forKey: "streamBitRate"); defaults.set(0, forKey: "cacheMB")
        defaults.set(false, forKey: "autoAlbumCover")
        let player = MusicPlayer.shared; player.stop(); player.shuffle = false
        defer {
            player.stop()
            if let oldRate { defaults.set(oldRate,forKey: "streamBitRate") } else { defaults.removeObject(forKey: "streamBitRate") }
            if let oldCache { defaults.set(oldCache,forKey: "cacheMB") } else { defaults.removeObject(forKey: "cacheMB") }
            if let oldCover { defaults.set(oldCover,forKey: "autoAlbumCover") } else { defaults.removeObject(forKey: "autoAlbumCover") }
        }
        let mp3 = try XCTUnwrap(Bundle(for: ProgressiveBufferTests.self).url(forResource: "silence-24s", withExtension: "mp3"))
        let audio = try Data(contentsOf: mp3)
        let fixture = try ChunkedAudioFixture(chunks: [Data(audio.prefix(96_044)), Data(audio.dropFirst(96_044))], gap: 9, mime: "audio/mpeg")
        defer { fixture.stop() }
        var track = Track(["id":"slow-current","duration":24])
        let source = try await fixture.start(); track.directURL = source.absoluteString
        let next = Track(["id":"must-not-advance","streamUrl":"http://127.0.0.1:1/unused"], kind: "radio")
        let started = Date()
        try await player.play([track,next])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "Playback preparation must not wait for the whole transfer")
        let item = try XCTUnwrap(player.debugCurrentOutput)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentOutput === item)
        XCTAssertEqual(fixture.requests, 1); XCTAssertTrue(player.error.isEmpty, player.error)
        for _ in 0..<200 { if player.debugOutputPosition >= 8 { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThanOrEqual(player.debugOutputPosition, 8, "\(player.diagnosticSnapshot())")
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentOutput === item)
        XCTAssertTrue(player.error.isEmpty, player.error)
        for _ in 0..<100 {
            // The downloader publishes completion before its MainActor callback
            // finishes restoring artwork scheduling. Both states are required.
            if player.diagnosticSnapshot()["progressive_complete"] as? Bool == true && !ArtworkNetworkState.shared.paused { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(player.diagnosticSnapshot()["progressive_complete"] as? Bool, true)
        XCTAssertFalse(ArtworkNetworkState.shared.paused)
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentOutput === item, "Download completion must not replace the playing item")
    }
}
