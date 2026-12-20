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
    init(chunks: [Data], gap: Double, chunked: Bool = true, responseDelay: Double = 0, mime: String = "audio/wav") throws {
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
        let buffer = ProgressiveSongBuffer(url: url, expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.25, totalTimeout: 2)
        do { try await buffer.waitPreRoll(); XCTFail("Silent connection must time out") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        let cancelled = ProgressiveSongBuffer(url: url, expectedDuration: 20, bitRateKbps: 128)
        let waiter = Task { try await cancelled.waitPreRoll() }
        waiter.cancel()
        do { try await waiter.value; XCTFail("Cancellation must throw") }
        catch { XCTAssertTrue(OperationCancellation.contains(error)) }
        cancelled.cancel()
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
        let item = try XCTUnwrap(player.debugCurrentItem)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentItem === item)
        XCTAssertEqual(fixture.requests, 1); XCTAssertTrue(player.error.isEmpty, player.error)
        for _ in 0..<200 { if item.currentTime().seconds >= 8 { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertGreaterThanOrEqual(item.currentTime().seconds, 8, "status=\(item.status.rawValue) failure=\(String(describing: item.error))")
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentItem === item)
        XCTAssertTrue(player.error.isEmpty, player.error)
        for _ in 0..<100 {
            if player.diagnosticSnapshot()["progressive_complete"] as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(player.diagnosticSnapshot()["progressive_complete"] as? Bool, true)
        XCTAssertFalse(ArtworkNetworkState.shared.paused)
        XCTAssertEqual(player.index, 0); XCTAssertTrue(player.debugCurrentItem === item, "Download completion must not replace the playing item")
    }
}
