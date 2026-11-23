import Foundation
#if !LEGACY_IOS15
import AppIntents
#endif

struct CatalogPodcastShow {
    let id: String
    let title: String
    let description: String
}
struct CatalogPodcastEpisode {
    let show: CatalogPodcastShow
    let track: Track
    let date: Date?
    var id: String { Data(show.id.utf8).base64EncodedString() + ":" + Data(track.id.utf8).base64EncodedString() }
    static func identifiers(_ id: String) -> (show: String, episode: String)? {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, id.count <= 2000,
              let a = Data(base64Encoded: String(parts[0])), let b = Data(base64Encoded: String(parts[1])),
              let show = String(data: a, encoding: .utf8), let episode = String(data: b, encoding: .utf8),
              !show.isEmpty, !episode.isEmpty else { return nil }
        return (show,episode)
    }
}
struct PodcastRequestText {
    let query: String
    let explicit: Bool
    let latest: Bool
    init(_ text: String) {
        explicit = text.range(of: "播客|podcast", options: [.regularExpression,.caseInsensitive]) != nil
        latest = text.range(of: "最新|最近一集|最近一期", options: .regularExpression) != nil
        query = AudioRequestText(text).query
            .replacingOccurrences(of: "^(?:收听|收聽|播客|podcast)\\s*", with: "", options: [.regularExpression,.caseInsensitive])
            .replacingOccurrences(of: "(?:的)?(?:播客)?(?:的)?(?:最新一集|最新一期|最新|最近一集|最近一期)$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?:的)?(?:播客|podcast)$", with: "", options: [.regularExpression,.caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Library {
    func podcastShows() async throws -> [CatalogPodcastShow] {
        try await items("podcasts").map { CatalogPodcastShow(id: $0.id, title: $0.title, description: $0.subtitle) }
    }
    func podcastEpisodes(showID: String? = nil) async throws -> [CatalogPodcastEpisode] {
        var params = ["includeEpisodes":"true"]
        if let showID { params["id"] = showID }
        let result = try await api("getPodcasts", params)
        let formatter = ISO8601DateFormatter(), fractions = ISO8601DateFormatter()
        fractions.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        return Self.objects((result["podcasts"] as? [String:Any])?["channel"]).flatMap { channel -> [CatalogPodcastEpisode] in
            let show = CatalogPodcastShow(id: channel["id"] as? String ?? "", title: channel["title"] as? String ?? "播客", description: channel["description"] as? String ?? "")
            return Self.objects(channel["episode"]).compactMap { episode in
                guard let id = episode["id"] as? String, !id.isEmpty,
                      let stream = episode["streamId"] as? String, !stream.isEmpty,
                      !["error","skipped","downloading","new"].contains(episode["status"] as? String ?? "") else { return nil }
                var value = episode
                if (value["artist"] as? String ?? "").isEmpty { value["artist"] = show.title }
                if (value["album"] as? String ?? "").isEmpty { value["album"] = show.title }
                if (value["coverArt"] as? String ?? "").isEmpty { value["coverArt"] = channel["coverArt"] }
                let text = episode["publishDate"] as? String ?? ""
                return CatalogPodcastEpisode(show: show, track: Track(value, kind: "podcast"), date: fractions.date(from: text) ?? formatter.date(from: text))
            }
        }
    }
    func podcastQueue(_ showID: String, latestFirst: Bool = true) async throws -> [Track] {
        let episodes = try await podcastEpisodes(showID: showID)
        guard latestFirst else { return episodes.map(\.track) }
        return episodes.enumerated().sorted {
            let a = $0.element.date ?? .distantPast, b = $1.element.date ?? .distantPast
            return a == b ? $0.offset < $1.offset : a > b
        }.map { $0.element.track }
    }
}

#if !LEGACY_IOS15
@AppEntity(schema: .audio.podcastShow)
struct PodcastShowEntity {
    static let defaultQuery = PodcastShowQuery()
    let id: String
    var title: String
    var showDescription: String?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
    init(_ show: CatalogPodcastShow) { id = show.id; title = show.title; showDescription = show.description }
}
struct PodcastShowQuery: EntityStringQuery {
    func suggestedEntities() async throws -> [PodcastShowEntity] { try await Library().podcastShows().map(PodcastShowEntity.init) }
    func entities(for identifiers: [String]) async throws -> [PodcastShowEntity] { try await suggestedEntities().filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [PodcastShowEntity] {
        let q = MusicText.normal(PodcastRequestText(string).query)
        guard !q.isEmpty else { return [] }
        return try await suggestedEntities().filter { MusicText.normal($0.title).contains(q) || q.contains(MusicText.normal($0.title)) }
    }
}
@AppEntity(schema: .audio.podcastEpisode)
struct PodcastEpisodeEntity {
    static let defaultQuery = PodcastEpisodeQuery()
    let id: String
    var title: String
    var showName: String?
    var show: PodcastShowEntity?
    var releaseDate: Date?
    var duration: Double?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(showName ?? "播客")") }
    init(_ episode: CatalogPodcastEpisode) {
        id = episode.id; title = episode.track.title; showName = episode.show.title
        show = PodcastShowEntity(episode.show); releaseDate = episode.date; duration = episode.track.duration
    }
}
struct PodcastEpisodeQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [PodcastEpisodeEntity] {
        var result: [PodcastEpisodeEntity] = []
        let decoded = identifiers.prefix(50).compactMap(CatalogPodcastEpisode.identifiers)
        for show in Set(decoded.map(\.show)).sorted() {
            let episodes = try await Library().podcastEpisodes(showID: show)
            result += episodes.filter { identifiers.contains($0.id) }.map(PodcastEpisodeEntity.init)
        }
        return result
    }
    func entities(matching string: String) async throws -> [PodcastEpisodeEntity] {
        let q = MusicText.normal(PodcastRequestText(string).query)
        guard !q.isEmpty else { return [] }
        return try await Library().podcastEpisodes().filter {
            let title = MusicText.normal($0.track.title), combined = MusicText.normal($0.show.title + $0.track.title)
            return title.contains(q) || combined == q
        }.prefix(50).map(PodcastEpisodeEntity.init)
    }
}
struct PlayPodcastIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放播客"
    static let description = IntentDescription("播放音乐服务器中已订阅、已就绪的播客频道，形成连续单集队列。可在快捷指令中预选频道。")
    @Parameter(title: "播客频道") var show: PodcastShowEntity
    @Parameter(title: "从最新一集开始", default: true) var latestFirst: Bool
    static var parameterSummary: some ParameterSummary { Summary("播放\(\.$show)播客") }
    @MainActor func perform() async throws -> some IntentResult {
        let tracks = try await Library().podcastQueue(show.id, latestFirst: latestFirst)
        guard !tracks.isEmpty else { throw MusicError("该播客没有已就绪的可播放单集，请先在服务器下载节目") }
        try await MusicPlayer.shared.play(tracks); return .result()
    }
}

#endif
