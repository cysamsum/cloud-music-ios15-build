import XCTest
import JavaScriptCore
@testable import CloudMusicAI

final class CoreTests: XCTestCase {
    func testBundledWordTimingChoosesClosestRecordingDuration() throws {
        let context=try XCTUnwrap(JSContext())
        for name in ["music-text","lyrics-core"] {
            let url=try XCTUnwrap(Bundle.main.url(forResource:name,withExtension:"js",subdirectory:"Lyrics"))
            context.evaluateScript(try String(contentsOf:url,encoding:.utf8))
        }
        let script="""
        (()=>{
          const c=LyricsCore,t={title:'不願為你',artist:'陳慧琳',duration:226};
          const nearest={trackName:'不愿为你',artistName:'陈慧琳',duration:225.906};
          const farther={...nearest,duration:227.2},other={...nearest,duration:229.064};
          return c.autoMatches([farther,other,nearest],t)[0]===nearest &&
            c.wordTimingMatches([farther,other,nearest],t).length===1 &&
            c.wordTimingMatches([nearest],t)[0]===nearest &&
            c.wordTimingMatches([other],t).length===0 &&
            c.wordTimingMatches([{...nearest,duration:228}],t).length===0 &&
            c.wordTimingMatches([{...nearest,duration:0}],t).length===0;
        })()
        """
        XCTAssertEqual(context.evaluateScript(script)?.toBool(),true,context.exception?.toString() ?? "Duration matching failed")
    }
    func testBundledSourceUpgradePreservesEditedPlugins() throws {
        let url=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"plugin-netease-v1",withExtension:"js"))
        let original=try String(contentsOf:url,encoding:.utf8)
        XCTAssertEqual(LyricsPlugin.upgradedBundledSource(id:"custom.netease",source:original,replacement:"new"),"new")
        XCTAssertEqual(LyricsPlugin.upgradedBundledSource(id:"custom.netease",source:original+"\n// user edit",replacement:"new"),original+"\n// user edit")
        XCTAssertEqual(LyricsPlugin.upgradedBundledSource(id:"custom.other",source:original,replacement:"new"),original)
    }
    func testBundledYRCParserRetainsWordDurationAndRests() throws {
        let context=try XCTUnwrap(JSContext())
        for name in ["music-text","lyrics-core"] {
            let url=try XCTUnwrap(Bundle.main.url(forResource:name,withExtension:"js",subdirectory:"Lyrics"))
            context.evaluateScript(try String(contentsOf:url,encoding:.utf8))
        }
        let script="""
        (()=>{
          const c=LyricsCore,p=c.parse('[2000,8000](2000,200,0)你(3500,1000,0)好(5000,4000,0)啊');
          const words=c.karaokeParts(p.rows,0,100);
          const plain=c.karaokeParts(c.parse('[00:02]普通歌词').rows,0,100);
          return words.length===3 && words[0].end===2.2 && words[1].start===3.5 && words[2].end===9 &&
            c.karaokeProgress(words[1],3)===0 && c.karaokeProgress(words[2],7)===.5 && plain.every(w=>w.start===2 && w.end===2);
        })()
        """
        XCTAssertEqual(context.evaluateScript(script)?.toBool(),true,context.exception?.toString() ?? "YRC word timing failed")
    }
    func testBundledLyricsMatcherRecognizesTraditionalAndSimplifiedNamesBothWays() throws {
        let context=try XCTUnwrap(JSContext())
        for name in ["music-text","lyrics-core"] {
            let url=try XCTUnwrap(Bundle.main.url(forResource:name,withExtension:"js",subdirectory:"Lyrics"))
            context.evaluateScript(try String(contentsOf:url,encoding:.utf8))
        }
        let checks="""
        (()=>{
          const c=LyricsCore,t={title:'吻別',artist:'張學友',album:'真愛',duration:305};
          const simple={trackName:'吻别',artistName:'张学友',duration:305};
          return c.sameTrack(simple,t) && c.sameTrack({trackName:'吻別',artistName:'張學友',duration:305},{title:'吻别',artist:'张学友',duration:305}) &&
            c.autoMatches([simple],t).length===1 && c.searchTrack(t).title==='吻别' && c.searchTrack(t).artist==='张学友' && t.title==='吻別' &&
            !c.sameTrack({...simple,trackName:'吻别 (Live)'},t) && !c.sameTrack({...simple,artistName:'其他歌手'},t);
        })()
        """
        XCTAssertTrue(try XCTUnwrap(context.evaluateScript(checks)).toBool())
        XCTAssertNil(context.exception)
    }
    func testServerNormalizationRetainsBasePath() throws {
        XCTAssertEqual(try Server.normalize(" https://example.org/music/rest/ "), "https://example.org/music")
        XCTAssertEqual(try Server.normalize("http://192.168.1.9:4533/"), "http://192.168.1.9:4533")
    }
    func testRejectsCredentialsQueriesAndOtherSchemes() {
        for address in ["file:///etc/passwd", "https://u:p@example.org", "https://example.org?token=x", "https://example.org#fragment", "example.org"] {
            XCTAssertThrowsError(try Server.normalize(address), address)
        }
    }
    func testSubsonicAuthNeverSendsRawPasswordAndEncodesPlus() throws {
        let s = Server(address: "https://example.org/music", username: "a+b", password: "secret")
        let url = try s.url("search3", ["query": "張學友 + 吻別", "u": "overridden"], salt: "abc")
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(params.first { $0.name == "u" }?.value, "a+b")
        XCTAssertEqual(params.first { $0.name == "s" }?.value, "abc")
        XCTAssertEqual(params.first { $0.name == "t" }?.value?.count, 32)
        XCTAssertFalse(url.absoluteString.contains("secret"))
        XCTAssertFalse(url.absoluteString.contains("+"))
        XCTAssertEqual(url.path, "/music/rest/search3.view")
    }
    func testOpenCCMatchesTraditionalAndFullWidth() {
        XCTAssertFalse(MusicText.mapping.isEmpty)
        XCTAssertEqual(MusicText.normal("張學友－吻別"), MusicText.normal("张学友 吻别"))
        XCTAssertEqual(MusicText.normal("ＡＢＣ　後來"), MusicText.normal("abc 后来"))
        XCTAssertNotEqual(MusicText.normal("吻別 (Live)"), MusicText.normal("吻别"))
    }
    func testPodcastUsesStreamIdButKeepsEpisodeIdentity() {
        let t = Track(["id": "episode-1", "streamId": "song-8", "title": "节目", "duration": 90], kind: "podcast")
        XCTAssertEqual(t.streamID, "song-8"); XCTAssertEqual(t.key, "podcast:episode-1")
    }
    func testRadioStreamsDoNotUseMusicServerCredentials() throws {
        let t = Track(["id": "1", "name": "电台", "streamUrl": "https://radio.example.org/live"], kind: "radio")
        XCTAssertEqual(try Library(server: Server()).stream(t).absoluteString, "https://radio.example.org/live")
    }
    func testUnconfiguredServerFailsWithoutNetwork() { XCTAssertThrowsError(try Server().url("ping")) }
    func testMissingPodcastStreamIdFails() {
        let t = Track(["id": "episode-1", "streamId": ""], kind: "podcast")
        XCTAssertThrowsError(try Library(server: Server(address: "https://example.org", username: "u")).stream(t))
    }
    func testMiniLyricsEnvelopeAndUTF8() {
        let bytes = Data("繁體測試".utf8), packet = LyricsNetwork.packet(bytes)
        XCTAssertEqual(packet.count, bytes.count + 22); XCTAssertEqual(packet[0], 2)
        XCTAssertEqual(Data(packet.dropFirst(22).map { $0 ^ packet[1] }), bytes)
    }
    func testCacheEvictsOldestAndProtectsPlayingFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = AudioCache(directory: root, limit: 1500)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old.mp3"), playing = root.appendingPathComponent("playing.mp3")
        try Data(repeating: 1, count: 1000).write(to: old)
        try Data(repeating: 2, count: 1000).write(to: playing)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: old.path)
        try await cache.trim(protect: playing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: playing.path))
        let usage = await cache.usage(); XCTAssertEqual(usage, 1000)
    }
    func testCacheReservationCannotEvictPlayingFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = AudioCache(directory: root, limit: 1000)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("playing.mp3")
        try Data(repeating: 0, count: 800).write(to: file)
        do { try await cache.trim(reserving: 500, protect: file); XCTFail("Must reject when the protected file fills the budget") }
        catch { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
    }
    func testFourBundledPluginsRegisterInsideNativeJavaScriptCore() throws {
        for name in ["kugou", "netease", "qqmusic", "minilyrics"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "plugin-" + name, withExtension: "js", subdirectory: "Lyrics"))
            let source = try String(contentsOf: url, encoding: .utf8)
            let result = LyricsNetwork.run(["operation": "validate", "source": source])
            XCTAssertNil(result["error"], "\(name): \(result)")
            XCTAssertEqual((result["data"] as? [String: Any])?["id"] as? String, "custom." + name)
        }
    }
    func testNativePluginPromiseUTF8AndCryptoBridge() throws {
        let source = """
        registerLyricsPlugin({id:'test.native',name:'Native',search:async(t,api)=>[{
          trackName:api.decodeBase64(api.encodeBase64('繁體歌詞')),
          artistName:'',duration:1,id:api.crypto({op:'md5',data:api.encodeBase64('abc')}).base64
        }],lyrics:async()=> '[00:00]test'});
        """
        let result = LyricsNetwork.run(["source": source, "operation": "search", "track": [:]])
        XCTAssertNil(result["error"], "\(result)")
        let candidate = try XCTUnwrap((result["data"] as? [[String: Any]])?.first)
        XCTAssertEqual(candidate["trackName"] as? String, "繁體歌詞")
        XCTAssertEqual(candidate["id"] as? String, "kAFQmDzST7DWlj99KOF/cg==")
    }
}
