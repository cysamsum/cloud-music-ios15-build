import XCTest
@testable import CloudMusicAI

final class CoreTests: XCTestCase {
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
}
