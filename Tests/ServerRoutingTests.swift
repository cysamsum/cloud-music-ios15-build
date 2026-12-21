import XCTest
import AVFoundation
@testable import CloudMusicAI

private final class RouteProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int,Data))?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let result=try Self.handler!(request)
            let response=HTTPURLResponse(url:request.url!,statusCode:result.0,httpVersion:nil,headerFields:nil)!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:result.1); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}

final class ServerRoutingTests:XCTestCase {
    let primary=Server(address:"https://primary.example.org/music",username:"u",password:"local-test")
    var configuration:ServerConfiguration {
        ServerConfiguration(primary:primary,backup1:"https://backup1.example.org/music",backup2:"http://192.168.1.9:4533",automaticFailover:true)
    }
    func testOldCredentialsMigrateWithoutChangingCacheOrQueueIdentity() throws {
        let old=try JSONEncoder().encode(primary)
        let config=try XCTUnwrap(ServerConfiguration.decodeStored(old))
        XCTAssertEqual(config.primary,primary); XCTAssertFalse(config.automaticFailover)
        XCTAssertEqual(config.backup1,""); XCTAssertEqual(config.backup2,"")
        XCTAssertEqual(try ServerConfiguration.decodeStored(JSONEncoder().encode(configuration)),configuration)
        XCTAssertEqual(configuration.primary.identity,config.primary.identity)
    }
    func testThreeAddressesNormalizeAndRetainSharedCredentials() throws {
        var value=configuration; value.backup1=" https://backup1.example.org/music/rest/ "
        value=try value.normalized()
        XCTAssertEqual(value.endpoints.count,3)
        XCTAssertEqual(value.backup1,"https://backup1.example.org/music")
        XCTAssertTrue(value.endpoints.allSatisfy { $0.username==primary.username && $0.password==primary.password })
    }
    func testSavedThreeEntryConfigurationMigratesAndRetainsManualSelection() throws {
        let old:[String:Any] = ["primary":["address":primary.address,"username":primary.username,"password":primary.password],"backup1":configuration.backup1,"backup2":configuration.backup2,"automaticFailover":true]
        let migrated=try XCTUnwrap(ServerConfiguration.decodeStored(JSONSerialization.data(withJSONObject:old)))
        XCTAssertEqual(migrated.preferredIndex,0); XCTAssertEqual(migrated.preferredServer,primary)
        for index in 0..<3 {
            var selected=configuration; selected.preferredIndex=index
            let restored=try XCTUnwrap(ServerConfiguration.decodeStored(JSONEncoder().encode(selected)))
            XCTAssertEqual(restored.preferredIndex,index)
            XCTAssertEqual(restored.preferredServer.address,selected.endpoints[index].address)
            XCTAssertEqual(Library(configuration:restored).server.identity,restored.preferredServer.identity)
        }
        var blank=configuration; blank.backup1=""; blank.preferredIndex=1
        XCTAssertThrowsError(try blank.normalized())
        var invalid=configuration; invalid.preferredIndex=4
        XCTAssertThrowsError(try invalid.normalized())
    }
    func testManualSelectionRoutesToEveryEntryEvenWhenAutomaticFailoverIsDisabled() async throws {
        let router=ServerRouter()
        for index in [2,1,0] {
            var selected=configuration; selected.preferredIndex=index; selected.automaticFailover=false
            var seen:[String]=[]
            let result=try await router.execute(configuration:selected) { server in seen.append(server.address); return server.address }
            XCTAssertEqual(result,selected.preferredServer.address)
            XCTAssertEqual(seen,[selected.preferredServer.address])
        }
    }
    func testManualReselectionOverridesStickyFallbackAndFailureDoesNotUseAnotherEntry() async throws {
        let router=ServerRouter(); var selected=configuration; selected.preferredIndex=2
        var seen:[String]=[]
        _ = try await router.execute(configuration:selected) { server in
            seen.append(server.address)
            if server.address==selected.backup2 { throw URLError(.cannotConnectToHost) }
            return server.address
        }
        XCTAssertEqual(seen,[selected.backup2,primary.address])
        await router.select(configuration:selected); seen=[]
        _ = try await router.execute(configuration:selected) { server in seen.append(server.address); return server.address }
        XCTAssertEqual(seen,[selected.backup2])
        selected.automaticFailover=false; seen=[]
        do {
            _ = try await router.execute(configuration:selected) { server -> String in seen.append(server.address); throw URLError(.timedOut) }
            XCTFail("Expected selected endpoint failure")
        } catch {}
        XCTAssertEqual(seen,[selected.backup2])
    }
    func testNetworkFailureTriesBothBackupsOnceAndHonorsDisabledSwitch() async throws {
        let router=ServerRouter(); var seen:[String]=[]
        let value=try await router.execute(configuration:configuration) { server in
            seen.append(server.address)
            if server.address != self.configuration.backup2 { throw URLError(.cannotFindHost) }
            return server.address
        }
        XCTAssertEqual(seen,configuration.endpoints.map(\.address)); XCTAssertEqual(value,configuration.backup2)
        var disabled=configuration; disabled.automaticFailover=false; seen=[]
        do { _ = try await router.execute(configuration:disabled) { server -> String in seen.append(server.address); throw URLError(.timedOut) }; XCTFail("Expected failure") }
        catch { XCTAssertEqual((error as NSError).code,NSURLErrorTimedOut) }
        XCTAssertEqual(seen,[primary.address])
    }
    func testWrongPasswordAndCancellationDoNotSwitchServers() async throws {
        let errors:[Error]=[MusicError("用户名或密码错误"), CancellationError(), URLError(.cancelled), ServerHTTPError(status:401)]
        for error in errors {
            let router=ServerRouter(); var attempts=0
            do { _ = try await router.execute(configuration:configuration) { _ -> String in attempts+=1; throw error }; XCTFail("Expected failure") } catch {}
            XCTAssertEqual(attempts,1)
        }
    }
    func testRecoveryExcludesAlreadyFailedAddressesAndStopsAtThree() async throws {
        let router=ServerRouter(); var seen:[String]=[]
        do {
            _ = try await router.execute(configuration:configuration,excluding:[primary.address]) { server -> String in
                seen.append(server.address); throw URLError(.networkConnectionLost)
            }; XCTFail("Expected failure")
        } catch {}
        XCTAssertEqual(seen,[configuration.backup1,configuration.backup2])
    }
    func testHTTPFailureActuallyRoutesSubsonicAndMP3PlaybackToBackup() async throws {
        let previous=HTTPClient.shared.session
        let config=URLSessionConfiguration.ephemeral; config.protocolClasses=[RouteProtocol.self]
        let session=URLSession(configuration:config); HTTPClient.shared.session=session
        defer { HTTPClient.shared.session=previous; session.invalidateAndCancel(); RouteProtocol.handler=nil }
        var hosts:[String]=[]
        RouteProtocol.handler = { request in
            let url=try XCTUnwrap(request.url); hosts.append(url.host ?? "")
            XCTAssertFalse(url.absoluteString.contains("local-test"))
            if url.host=="primary.example.org" { return (503,Data()) }
            return (200,Data(#"{"subsonic-response":{"status":"ok"}}"#.utf8))
        }
        let library=Library(configuration:configuration)
        let result=try await library.api("ping")
        XCTAssertEqual(result["status"] as? String,"ok")
        let source=try await library.playbackSource(Track(["id":"song-42","title":"测试.flac"]))
        XCTAssertEqual(source.server.address,configuration.backup1)
        XCTAssertEqual(source.url.host,"backup1.example.org")
        let query=URLComponents(url:source.url,resolvingAgainstBaseURL:false)?.queryItems
        XCTAssertEqual(query?.first { $0.name=="id" }?.value,"song-42")
        XCTAssertEqual(query?.first { $0.name=="format" }?.value,"mp3")
        XCTAssertEqual(query?.first { $0.name=="estimateContentLength" }?.value,"true")
        XCTAssertEqual(Array(hosts.prefix(2)),["primary.example.org","backup1.example.org"])
    }
    @MainActor func testNativePlayerRestoresPositionAfterItemBecomesReady() async throws {
        let player=MusicPlayer.shared
        let track=Track(["id":"resume-test","title":"续播测试","duration":64])
        defer { player.stop() }
        try await player.debugResumeLocal(IntegrationFixture.audio(seconds:64),track:track,position:17)
        for _ in 0..<100 {
            if (player.diagnosticSnapshot()["time_control"] as? Int)==2 && player.elapsed>=17 { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertTrue(player.error.isEmpty,player.error)
        XCTAssertGreaterThanOrEqual(player.elapsed,17)
        XCTAssertLessThan(player.elapsed,22,"Restored playback must not restart at zero")
        XCTAssertGreaterThanOrEqual(player.diagnosticSnapshot()["item_elapsed"] as? Double ?? 0,16.8)
        player.pause(); let paused=player.elapsed
        try await Task.sleep(for:.milliseconds(300))
        XCTAssertFalse(player.playing); XCTAssertEqual(player.elapsed,paused,accuracy:0.3)
    }
}
