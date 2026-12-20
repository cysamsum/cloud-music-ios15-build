import XCTest
import Network
@testable import CloudMusicAI

private final class TrickleRangeFixture: @unchecked Sendable {
    enum Reply { case range, ignored, wrongTotal, changedOverlap }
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
            let first = self.count == 1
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
                let ignored = self.reply == .ignored
                var body = ignored ? self.audio : Data(self.audio.dropFirst(Int(start)))
                if self.reply == .changedOverlap { body[body.startIndex] ^= 1 }
                let total = self.audio.count + (self.reply == .wrongTotal ? 1 : 0)
                let framing = ignored ? "200 OK\r\n" : "206 Partial Content\r\nContent-Range: bytes \(start)-\(self.audio.count-1)/\(total)\r\n"
                let header = "HTTP/1.1 \(framing)Content-Type: audio/wav\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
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
}
