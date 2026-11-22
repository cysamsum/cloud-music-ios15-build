import XCTest
@testable import CloudMusicAI

final class PodcastTests: XCTestCase {
    private var library: Library {
        Library(server: Server()) { method,params in
            guard method == "getPodcasts" else { return [:] }
            return ["podcasts":["channel":[["id":"channel:1", "title":"古典音樂風", "description":"说明", "coverArt":"channel-cover", "episode":[
                ["id":"episode:old", "streamId":"stream-old", "title":"亨德爾：第七號組曲", "duration":160, "status":"completed", "publishDate":"2026-10-01T08:00:00Z"],
                ["id":"episode:new", "streamId":"stream-new", "title":"布里頓：簡單交響曲", "duration":200, "status":"completed", "publishDate":"2026-11-20T08:00:00.000Z"],
                ["id":"broken", "streamId":"stream-broken", "title":"不可播", "status":"error"],
                ["id":"pending", "title":"未下载", "status":"new"]
            ]]]]]
        }
    }
    func testPodcastQueriesKeepPlayableStreamIDsAndInheritChannelMetadata() async throws {
        let shows = try await library.podcastShows()
        XCTAssertEqual(shows.count, 1); XCTAssertEqual(shows.first?.title, "古典音樂風")
        let episodes = try await library.podcastEpisodes(showID: "channel:1")
        XCTAssertEqual(episodes.count, 2)
        XCTAssertEqual(episodes[0].track.id, "episode:old")
        XCTAssertEqual(episodes[0].track.streamID, "stream-old")
        XCTAssertEqual(episodes[0].track.artist, "古典音樂風")
        XCTAssertEqual(episodes[0].track.album, "古典音樂風")
        XCTAssertEqual(episodes[0].track.cover, "channel-cover")
        XCTAssertEqual(episodes[0].track.kind, "podcast")
        XCTAssertEqual(CatalogPodcastEpisode.identifiers(episodes[0].id)?.show, "channel:1")
        XCTAssertEqual(CatalogPodcastEpisode.identifiers(episodes[0].id)?.episode, "episode:old")
    }
    func testPodcastChannelFormsAContinuousNewestFirstQueue() async throws {
        let latest = try await library.podcastQueue("channel:1")
        XCTAssertEqual(latest.map(\.id), ["episode:new", "episode:old"])
        let serverOrder = try await library.podcastQueue("channel:1", latestFirst:false)
        XCTAssertEqual(serverOrder.map(\.id), ["episode:old", "episode:new"])
    }
    func testSiriResolvesTraditionalPodcastShowAndLatestSingleEpisode() async throws {
        let shows = try await AudioCatalog.resolve("播放古典音乐风播客", library:library)
        guard case .podcastShow(let show) = shows.first else { return XCTFail("Podcast was not resolved as a show") }
        XCTAssertEqual(show.id, "channel:1")
        let queue = try await AudioCatalog.tracks(for: .podcastShow(show), library:library)
        XCTAssertEqual(queue.map(\.streamID), ["stream-new", "stream-old"])
        let episodes = try await AudioCatalog.resolve("古典音乐风播客最新一集", library:library)
        guard case .podcastEpisode(let episode) = episodes.first else { return XCTFail("Latest episode was not resolved") }
        XCTAssertEqual(episode.title, "布里頓：簡單交響曲")
        let single = try await AudioCatalog.tracks(for: .podcastEpisode(episode), library:library)
        XCTAssertEqual(single.map(\.streamID), ["stream-new"])
    }
    func testNamedPodcastEpisodeUsesPodcastStreamInsteadOfSongLookup() async throws {
        let values = try await AudioCatalog.resolve("播放亨德尔：第七号组曲播客", library:library)
        guard case .podcastEpisode(let episode) = values.first else { return XCTFail("Named episode missing") }
        let tracks = try await AudioCatalog.tracks(for: .podcastEpisode(episode), library:library)
        XCTAssertEqual(tracks.count, 1); XCTAssertEqual(tracks[0].kind, "podcast")
        XCTAssertEqual(tracks[0].id, "episode:old"); XCTAssertEqual(tracks[0].streamID, "stream-old")
    }
}
