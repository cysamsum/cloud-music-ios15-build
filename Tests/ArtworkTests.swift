import XCTest
import UIKit
@testable import CloudMusicAI

private final class CoverProtocol:URLProtocol {
    static var requests:[URL] = []
    static var image = Data()
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!; Self.requests.append(url)
        let data:Data
        if url.host == "cover.example.org" { data = Self.image }
        else {
            let song:[String:Any] = ["name":"吻别","id":2,"artists":[["name":"张学友"]],"album":["id":1,"name":"吻别","picUrl":"https://cover.example.org/front.jpg"],"duration":245000]
            data = try! JSONSerialization.data(withJSONObject:["result":["songs":[song],"albums":[]]])
        }
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Length":String(data.count)])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ArtworkTests:XCTestCase {
    func testOnlyThePlayingCoverCanUseABufferedPlaybackWindow() async throws {
        let renderer = UIGraphicsImageRenderer(size:CGSize(width:4,height:4))
        CoverProtocol.image = try XCTUnwrap(renderer.image { context in UIColor.blue.setFill(); context.fill(CGRect(x:0,y:0,width:4,height:4)) }.jpegData(compressionQuality:0.8))
        CoverProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CoverProtocol.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = ArtworkStore(directory:root,session:session)
        let server = Server(address:"https://private.invalid",username:"private")
        let current = Track(["id":"current","title":"吻别","artist":"张学友"])
        let another = Track(["id":"another","title":"吻别","artist":"张学友"])
        let owner = UUID(), replacement = UUID()
        await store.suspendForAudio(owner:owner)
        await store.allowPlaybackCover(owner:owner,key:current.key)
        let list = await store.load(current,server:server,online:true)
        let otherPlayback = await store.load(another,server:server,online:true,playback:true)
        XCTAssertNil(list); XCTAssertNil(otherPlayback); XCTAssertTrue(CoverProtocol.requests.isEmpty)
        let cover = await store.load(current,server:server,online:true,playback:true)
        XCTAssertNotNil(cover, "The current cover must load before the full audio download finishes")
        let count = CoverProtocol.requests.count
        XCTAssertGreaterThan(count,0)
        await store.allowPlaybackCover(owner:owner,key:nil)
        let cached = await store.load(current,server:server,online:true,allowNetwork:false)
        XCTAssertNotNil(cached); XCTAssertEqual(CoverProtocol.requests.count,count)
        await store.suspendForAudio(owner:replacement)
        await store.allowPlaybackCover(owner:owner,key:another.key)
        await store.resumeAfterAudio(owner:owner)
        let stale = await store.load(another,server:server,online:true,playback:true)
        XCTAssertNil(stale); XCTAssertEqual(CoverProtocol.requests.count,count)
        await store.allowPlaybackCover(owner:replacement,key:another.key)
        let next = await store.load(another,server:server,online:true,playback:true)
        XCTAssertNotNil(next); XCTAssertGreaterThan(CoverProtocol.requests.count,count)
    }
    func testOnlineMatchingIsNotShortCircuitedByExistingServerCoverAndPersistsSource() async throws {
        let renderer = UIGraphicsImageRenderer(size:CGSize(width:4,height:4))
        CoverProtocol.image = try XCTUnwrap(renderer.image { context in UIColor.red.setFill(); context.fill(CGRect(x:0,y:0,width:4,height:4)) }.jpegData(compressionQuality:0.8))
        CoverProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [CoverProtocol.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Server(address:"https://private.invalid",username:"private")
        let track = Track(["id":"1","title":"張學友-吻別.mp3","artist":"張學友","coverArt":"folder-cover"])
        let store = ArtworkStore(directory:root,session:session)
        let found = await store.load(track,server:server,online:true)
        XCTAssertNotNil(found?.image); XCTAssertEqual(found?.source,"网易云音乐 · 吻别")
        XCTAssertTrue(CoverProtocol.requests.contains { $0.host == "music.163.com" })
        XCTAssertFalse(CoverProtocol.requests.contains { $0.host == "private.invalid" })
        let count = CoverProtocol.requests.count
        let cached = await ArtworkStore(directory:root,session:session).load(track,server:server,online:true)
        XCTAssertEqual(cached?.source,found?.source); XCTAssertEqual(CoverProtocol.requests.count,count)
        XCTAssertNotEqual(ArtworkStore.key(track,server:server,online:true),ArtworkStore.key(track,server:server,online:false))
        let owner = UUID(), replacement = UUID()
        await store.suspendForAudio(owner: owner)
        // Disk/memory artwork still works while audio owns the connection budget.
        let whilePaused = await store.load(track,server:server,online:true,allowNetwork:false)
        XCTAssertNotNil(whilePaused)
        var uncached = track; uncached.id = "uncached"
        let deferred = await store.load(uncached,server:server,online:true)
        XCTAssertNil(deferred); XCTAssertEqual(CoverProtocol.requests.count,count)
        await store.suspendForAudio(owner: replacement)
        await store.resumeAfterAudio(owner: owner)
        let stillDeferred = await store.load(uncached,server:server,online:true)
        XCTAssertNil(stillDeferred); XCTAssertEqual(CoverProtocol.requests.count,count)
        await store.resumeAfterAudio(owner: replacement)
        let resumed = await store.load(uncached,server:server,online:true)
        XCTAssertNotNil(resumed)
        XCTAssertGreaterThan(CoverProtocol.requests.count,count)
    }
    func testBrainzRecordingParserUsesReleaseCoverAndRejectsWrongArtist() {
        let root:[String:Any] = ["recordings":[["id":"recording","title":"Always Be My Baby","length":258000,"artist-credit":[["name":"Mariah Carey"]],"releases":[["id":"a9b3b9b7-39e8-47b5-8532-fdf33885e046","title":"Daydream"]]]]]
        let candidates = AlbumMatch.brainzCandidates(root,byAlbum:false)
        XCTAssertEqual(candidates.first?.album,"Daydream"); XCTAssertEqual(candidates.first?.duration,258)
        let track = Track(["id":"x","title":"Always Be My Baby","artist":"Mariah Carey","album":"Daydream"])
        XCTAssertNotNil(AlbumMatch.best(candidates,track:track,byAlbum:false))
        var wrong = track; wrong.artist = "Another Singer"
        XCTAssertNil(AlbumMatch.best(candidates,track:wrong,byAlbum:false))
    }
}
