import XCTest
import Network
@testable import CloudMusicAI

private final class TrickleRangeFixture: @unchecked Sendable {
    enum Reply { case range, ignored, wrongTotal, changedOverlap, repeatedProgress, overlapOnly, ignoredPrefixOnly }
    private let listener: NWListener
    private let work = DispatchQueue(label: "cloudmusic.test.range-recovery")
    private let audio: Data
    private let reply: Reply
    private var connections: [NWConnection] = []
    private var offsets: [Int64] = []
    private var count = 0
    var requests: Int { work.sync { count } }
    var ranges: [Int64] { work.sync { offsets } }
    init(audio: Data, reply: Reply) throws {
        self.audio = audio; self.reply = reply
        listener = try NWListener(using: .tcp, on: .any)
    }
    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.count += 1; self.connections.append(connection)
            let requestNumber = self.count
            let first = requestNumber == 1
            connection.start(queue: self.work)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data,_,_,_ in
                let text = String(decoding: data ?? Data(), as: UTF8.self)
                if first {
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(self.audio.count)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(header.utf8) + self.audio.prefix(240_000), completion: .contentProcessed { _ in
                        var cursor = 240_000
                        func trickle() {
                            guard cursor < 240_032 else { return }
                            let byte = self.audio.subdata(in: cursor..<(cursor+1)); cursor += 1
                            connection.send(content: byte, completion: .contentProcessed { error in
                                guard error == nil else { return }
                                self.work.asyncAfter(deadline: .now() + 0.08, execute: trickle)
                            })
                        }
                        self.work.asyncAfter(deadline: .now() + 0.08, execute: trickle)
                    })
                    return
                }
                let range = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range:") }
                let start = range?.components(separatedBy: "bytes=").last?.split(separator: "-").first.flatMap { Int64($0) } ?? 0
                self.offsets.append(start)
                let ignored = self.reply == .ignored || self.reply == .ignoredPrefixOnly
                var body = ignored ? self.audio : Data(self.audio.dropFirst(Int(start)))
                if self.reply == .changedOverlap { body[body.startIndex] ^= 1 }
                let total = self.audio.count + (self.reply == .wrongTotal ? 1 : 0)
                let framing = ignored ? "200 OK\r\n" : "206 Partial Content\r\nContent-Range: bytes \(start)-\(self.audio.count-1)/\(total)\r\n"
                let header = "HTTP/1.1 \(framing)Content-Type: audio/wav\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                // Keep the declared response open but stop supplying audio.
                // A retry may replay bytes without making any new progress.
                let partialCount: Int?
                if self.reply == .repeatedProgress && requestNumber < 4 { partialCount = 65_536 + 96_000 }
                else if self.reply == .overlapOnly { partialCount = 65_536 }
                else if self.reply == .ignoredPrefixOnly { partialCount = Int(start) + 65_536 }
                else { partialCount = nil }
                if let partialCount {
                    connection.send(content: Data(header.utf8) + body.prefix(partialCount), completion: .contentProcessed { _ in })
                    return
                }
                connection.send(content: Data(header.utf8) + body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    self.work.asyncAfter(deadline: .now() + 0.1) { connection.cancel() }
                })
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: URL(string: "http://127.0.0.1:\(self.listener.port!.rawValue)/audio")!)
                case .failed(let error): self.listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: work)
        }
    }
    func stop() { work.sync { listener.cancel(); connections.forEach { $0.cancel() }; connections = [] } }
}

final class ResumableStreamTests: XCTestCase {
    private func recover(_ reply: TrickleRangeFixture.Reply, shouldSucceed: Bool) async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try TrickleRangeFixture(audio: audio, reply: reply)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.4, totalTimeout: 12)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        for _ in 0..<100 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(buffer.isFinished)
        XCTAssertEqual(fixture.requests, 2, "Tiny packets must not indefinitely reset the watchdog")
        let offset = try XCTUnwrap(fixture.ranges.first)
        XCTAssertGreaterThan(offset, 170_000); XCTAssertLessThan(offset, 180_000, "Resume must overlap 64 KiB, rather than reread the whole song")
        if shouldSucceed {
            XCTAssertNil(buffer.failure); XCTAssertNotNil(buffer.completedSong)
            XCTAssertEqual(try Data(contentsOf: buffer.fileURL), audio, "No gaps or duplicated overlap bytes")
        } else {
            XCTAssertNotNil(buffer.failure); XCTAssertNil(buffer.completedSong)
            let retained = try Data(contentsOf: buffer.fileURL)
            XCTAssertLessThan(retained.count, 241_000)
            XCTAssertEqual(retained, Data(audio.prefix(retained.count)), "Changed or mismatched range must not be appended")
        }
    }
    func testTrickleCannotPreventOverlappingRangeRecoveryWithoutETag() async throws { try await recover(.range, shouldSucceed: true) }
    func testIgnoredRangeFallsBackToComparingWholePrefix() async throws { try await recover(.ignored, shouldSucceed: true) }
    func testChangedOverlapIsRejectedBeforeAppending() async throws { try await recover(.changedOverlap, shouldSucceed: false) }
    func testWrongRangeTotalIsRejectedBeforeAppending() async throws { try await recover(.wrongTotal, shouldSucceed: false) }

    func testThreeSeparatedOutagesRecoverAndFinishWithoutDiscardingDownloadedAudio() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try TrickleRangeFixture(audio: audio, reply: .repeatedProgress)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.4, totalTimeout: 20)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        for _ in 0..<180 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(buffer.isFinished)
        XCTAssertNil(buffer.failure); XCTAssertNotNil(buffer.completedSong)
        XCTAssertEqual(fixture.requests, 4, "Successful forward progress must restore the recovery budget")
        XCTAssertEqual(fixture.ranges.count, 3)
        if fixture.ranges.count == 3 {
            XCTAssertEqual(fixture.ranges[1]-fixture.ranges[0], 96_000)
            XCTAssertEqual(fixture.ranges[2]-fixture.ranges[1], 96_000)
        }
        XCTAssertEqual(try Data(contentsOf: buffer.fileURL), audio, "All previously downloaded bytes must be retained exactly")
    }

    private func rejectReplayOnly(_ reply: TrickleRangeFixture.Reply) async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try TrickleRangeFixture(audio: audio, reply: reply)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.4, totalTimeout: 20)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        for _ in 0..<130 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(buffer.isFinished, "Replayed bytes alone must not replenish retries")
        XCTAssertEqual(fixture.requests, 3, "Two consecutive failed recoveries must stop before the total deadline")
        XCTAssertNotNil(buffer.failure); XCTAssertNil(buffer.completedSong)
        XCTAssertLessThan(buffer.progress.bytes, 241_000)
        XCTAssertEqual(try Data(contentsOf: buffer.fileURL), Data(audio.prefix(Int(buffer.progress.bytes))))
    }

    func testReplayedOverlapCannotRestoreTheRetryBudget() async throws { try await rejectReplayOnly(.overlapOnly) }
    func testIgnoredRangePrefixCannotRestoreTheRetryBudget() async throws { try await rejectReplayOnly(.ignoredPrefixOnly) }

    func testTotalDeadlineStillAppliesAfterRecoveryMakesNewProgress() async throws {
        let audio = try Data(contentsOf: IntegrationFixture.audio(seconds: 20))
        let fixture = try TrickleRangeFixture(audio: audio, reply: .repeatedProgress)
        defer { fixture.stop() }
        let buffer = ProgressiveSongBuffer(url: try await fixture.start(), expectedDuration: 20, bitRateKbps: 128, idleTimeout: 0.4, totalTimeout: 4)
        defer { buffer.cancel() }
        try await buffer.waitPreRoll()
        for _ in 0..<65 { if buffer.isFinished { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(buffer.isFinished)
        XCTAssertGreaterThan(buffer.progress.bytes, 300_000, "Must exercise recovery that made new progress")
        XCTAssertNotNil(buffer.failure); XCTAssertNil(buffer.completedSong)
        XCTAssertEqual(fixture.requests, 2, "Forward progress must not restart the total deadline")
    }
}
