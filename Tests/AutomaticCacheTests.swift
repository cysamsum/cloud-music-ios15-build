import XCTest
@testable import CloudMusicAI

final class AutomaticCacheTests: XCTestCase {
    func testCachedSongUsesItsOwnDurationAndRejectsAnOldTruncatedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AudioCache(directory: root, limit: 1024 * 1024)
        let server = Server(), track = Track(["id":"old-cache", "duration":4])
        let song = PreparedSong(url:try IntegrationFixture.audio(seconds:4),duration:4,temporary:false)
        _ = try await cache.retainComplete(song,track:track,server:server,protect:nil)
        let valid = try await cache.playable(track,server:server)
        XCTAssertEqual(valid?.duration ?? 0,4,accuracy:0.1)
        var wrong = track; wrong.duration = 64
        let rejected = try await cache.playable(wrong,server:server)
        XCTAssertNil(rejected)
        let removed = await cache.cached(track,server:server); XCTAssertNil(removed)
    }
    func testListeningStoresCompletedSongAndEvictsOldFilesWithinLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("buffer.mp3")
        try Data(repeating: 1, count: 4096).write(to: source)
        let cache = AudioCache(directory: root.appendingPathComponent("cache"), limit: 8192)
        let server = Server(address:"https://example.invalid",username:"test",password:"")
        let first = Track(["id":"1"]), second = Track(["id":"2"]), third = Track(["id":"3"])
        let song = PreparedSong(url:source,duration:10,temporary:false)
        let a = try await cache.retainComplete(song,track:first,server:server,protect:nil)
        let protected = try XCTUnwrap(a)
        let b = try await cache.retainComplete(song,track:second,server:server,protect:protected)
        XCTAssertNotNil(b)
        _ = try await cache.retainComplete(song,track:third,server:server,protect:protected)
        let usage = await cache.usage()
        XCTAssertLessThanOrEqual(usage,8192)
        let retained = await cache.cached(first,server:server), evicted = await cache.cached(second,server:server)
        XCTAssertNotNil(retained); XCTAssertNil(evicted)
        XCTAssertTrue(FileManager.default.fileExists(atPath:source.path),"Cache promotion must not delete the playing buffer")
    }
    func testDisabledCacheDoesNotPersistACompletedSongAndRadioIsNotCached() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let source = root.appendingPathComponent("buffer.mp3"); try Data([1,2,3]).write(to:source)
        let song = PreparedSong(url:source,duration:10,temporary:false), server = Server()
        let off = AudioCache(directory:root.appendingPathComponent("off"),limit:0)
        let saved = try await off.retainComplete(song,track:Track(["id":"1"]),server:server,protect:nil)
        XCTAssertNil(saved)
        let usage = await off.usage(); XCTAssertEqual(usage,0)
        let on = AudioCache(directory:root.appendingPathComponent("on"),limit:8192)
        let radio = try await on.retainComplete(song,track:Track(["id":"r"],kind:"radio"),server:server,protect:nil)
        XCTAssertNil(radio)
    }
}
