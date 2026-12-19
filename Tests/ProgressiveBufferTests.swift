import XCTest
import Network
@testable import CloudMusicAI

private final class ChunkedAudioFixture: @unchecked Sendable {
    private let listener: NWListener
    private let work = DispatchQueue(label: "cloudmusic.progressive.test")
    let chunks: [Data]
    let gap: Double
    init(chunks: [Data], gap: Double) { self.chunks = chunks; self.gap = gap; listener = try! NWListener(using: .tcp, on: .any) }
    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.work)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _,_,_,_ in
                let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: \(self.chunks.reduce(0) { $0 + $1.count })\r\nConnection: close\r\n\r\n"
                var index = 0
                func sendNext() {
                    guard index < self.chunks.count else { self.work.asyncAfter(deadline: .now() + 0.5) { connection.cancel() }; return }
                    let data = self.chunks[index]; index += 1
                    connection.send(content: index == 1 ? Data(header.utf8) + data : data, completion: .contentProcessed { _ in
                        self.work.asyncAfter(deadline: .now() + self.gap, execute: sendNext)
                    })
                }
                sendNext()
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
    func stop() { listener.cancel() }
}

final class ProgressiveBufferTests: XCTestCase {
    func testPreRollBytesClampedByBitrateAndDuration() {
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 320), 800_000)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 64), 768 * 1024)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 128), 768 * 1024)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 300, bitRateKbps: 2000), 4 * 1024 * 1024)
        XCTAssertEqual(ProgressivePolicy.preRollBytes(expectedDuration: 4, bitRateKbps: 128), 768 * 1024)
    }
    func testSwapPolicyOnlySwapsAtStartOrNearEnd() {
        XCTAssertFalse(ProgressivePolicy.shouldSwap(elapsed: 60, partialSeconds: 100, ready: false))
        XCTAssertTrue(ProgressivePolicy.shouldSwap(elapsed: 1, partialSeconds: 100, ready: true))
        XCTAssertTrue(ProgressivePolicy.shouldSwap(elapsed: 97, partialSeconds: 100, ready: true))
        XCTAssertFalse(ProgressivePolicy.shouldSwap(elapsed: 50, partialSeconds: 100, ready: true))
    }
    func testEndActionMatrix() {
        XCTAssertEqual(ProgressivePolicy.endAction(ready: true, failed: false, retries: 0), .swap)
        XCTAssertEqual(ProgressivePolicy.endAction(ready: false, failed: true, retries: 1), .retry)
        XCTAssertEqual(ProgressivePolicy.endAction(ready: false, failed: true, retries: 2), .stop)
        XCTAssertEqual(ProgressivePolicy.endAction(ready: false, failed: false, retries: 0), .wait)
    }
    func testProgressiveBufferStartsAtPreRollBeforeDownloadFinishes() async throws {
        var header = Data("RIFF\0\0\0\0WAVEfmt ".utf8)
        header += Data([0x10,0,0,0,1,0,1,0,0x80,0x3E,0,0,0x80,0x3E,0,0,2,0,16,0])
        header += Data("data".utf8)
        let payload = 1_600_000 - header.count - 4
        var sizeLE = Data(count: 4)
        withUnsafeBytes(of: UInt32(payload).littleEndian) { sizeLE.replaceSubrange(0..<4, with: $0) }
        header += sizeLE
        let body = Data(count: payload)
        let first = header + Data(body.prefix(800_000 - header.count))
        let second = Data(body.suffix(payload - 800_000))
        let fixture = ChunkedAudioFixture(chunks: [first, second], gap: 0.6)
        defer { fixture.stop() }
        let url = try await fixture.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = ProgressiveSongBuffer(url: url, expectedDuration: 0, bitRateKbps: 128, directory: folder)
        var completed = false
        buffer.onComplete = { _ in completed = true }
        buffer.start()
        let start = Date()
        try await buffer.waitPreRoll()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "预滚应在首块数据后立即返回")
        XCTAssertFalse(completed, "第二块未到时应仍在下载")
        XCTAssertGreaterThanOrEqual(buffer.progress.bytes, 768 * 1024)
        XCTAssertLessThanOrEqual(buffer.progress.bytes, Int64(first.count))
        XCTAssertEqual(first.count, 800_000)
        for _ in 0..<100 { if buffer.progress.bytes >= Int64(first.count + second.count) { break }; try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(buffer.progress.bytes, Int64(first.count + second.count), "下载字节应到满")
        XCTAssertTrue(completed || buffer.completedSong != nil, "整首歌下完后应触发完成")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }
    func testSilentConnectionFailsPreRollWithTimeout() async throws {
        let fixture = ChunkedAudioFixture(chunks: [Data()], gap: 2)
        defer { fixture.stop() }
        let url = try await fixture.start()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = ProgressiveSongBuffer(url: url, expectedDuration: 300, bitRateKbps: 128, directory: folder, idleTimeout: 0.25, totalTimeout: 2)
        do { try await buffer.waitPreRoll(); XCTFail("静默连接应超时失败") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
