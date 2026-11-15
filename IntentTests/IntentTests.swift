import XCTest
import AppIntentsTesting

final class IntentTests: XCTestCase {
    var definitions: IntentDefinitions!
    override func setUp() async throws {
        await MainActor.run {
            let app = XCUIApplication()
            app.launchArguments = ["--integration-tests"]
            app.launch()
        }
        let appID = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "MusicAppBundleIdentifier") as? String)
        definitions = IntentDefinitions(bundleIdentifier: appID)
    }
    func testTraditionalSongEntityLookup() async throws {
        let songs = try await definitions.entities["SongEntity"].entities(matching: "张学友")
        XCTAssertEqual(songs.count, 1)
        let title: String = try songs[0].title
        XCTAssertEqual(title, "吻別")
    }
    func testSearchIntentThroughSystemStack() async throws {
        let result = try await definitions.intents["SearchMusicIntent"].makeIntent(query: "吻別").run()
        let count: Int = try result.value.count
        XCTAssertEqual(count, 1)
    }
    func testPlaylistEntityLookup() async throws {
        let lists = try await definitions.entities["PlaylistEntity"].entities(matching: "测试列表")
        XCTAssertEqual(lists.count, 1)
    }
    func testRadioEntityLookup() async throws {
        let stations = try await definitions.entities["RadioEntity"].entities(matching: "香港电台")
        XCTAssertEqual(stations.count, 1)
        let title: String = try stations[0].title; XCTAssertEqual(title, "香港電台")
    }
    func testHeadphoneActionHasNoRequiredParameterAndPauses() async throws {
        _ = try await definitions.intents["ResumeMusicIntent"].makeIntent().run()
        _ = try await definitions.intents["PauseMusicIntent"].makeIntent().run()
    }
}
