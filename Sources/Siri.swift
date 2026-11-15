// Audio schema shapes adapted from Apple's CosmoTunes sample. See Apple-LICENSE.txt.
import AppIntents
import MediaIntents
import Foundation
import CoreSpotlight

@UnionValue
enum PlaylistOwnerUnion {
    case curator(String)
    case person(IntentPerson)
}

@AppEntity(schema: .audio.song)
struct SongEntity: IndexedEntity {
    static let defaultQuery = SongQuery()
    let id: String
    var title: String
    var artistName: String
    var albumTitle: String?
    var composerName: String?
    var internationalStandardRecordingCode: String?
    var album: AlbumEntity?
    var artists: [ArtistEntity]
    var composers: [ArtistEntity]
    var duration: TimeInterval
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(artistName)") }
    init(_ track: Track) {
        id = track.id; title = track.title; artistName = track.artist; albumTitle = track.album; duration = track.duration
        composerName = nil; internationalStandardRecordingCode = nil; album = nil; artists = []; composers = []
    }
}

struct SongQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SongEntity] {
        var values: [SongEntity] = []
        for id in identifiers.prefix(100) { values.append(SongEntity(try await Library().song(id))) }
        return values
    }
    func entities(matching string: String) async throws -> [SongEntity] { try await Library().search(string).map(SongEntity.init) }
    func suggestedEntities() async throws -> [SongEntity] { try await Library().favorites().prefix(20).map(SongEntity.init) }
}

@AppEntity(schema: .audio.artist)
struct ArtistEntity {
    static let defaultQuery = ArtistQuery()
    var id: String
    var name: String
    var albums: [AlbumEntity]
    var songs: [SongEntity]
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
    init(id: String, name: String) { self.id = id; self.name = name; albums = []; songs = [] }
}
struct ArtistQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ArtistEntity] {
        var values: [ArtistEntity] = []
        for id in identifiers.prefix(50) {
            let r = try await Library().api("getArtist", ["id": id])
            if let a = r["artist"] as? [String: Any], let name = a["name"] as? String { values.append(ArtistEntity(id: id, name: name)) }
        }
        return values
    }
}

@AppEntity(schema: .audio.album)
struct AlbumEntity {
    static let defaultQuery = AlbumQuery()
    var id: String
    var title: String
    var artistName: String
    var artists: [ArtistEntity]
    var songs: [SongEntity]
    var universalProductCode: String?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(artistName)") }
    init(id: String, title: String, artistName: String, songs: [SongEntity]) {
        self.id = id; self.title = title; self.artistName = artistName; self.songs = songs
        artists = []; universalProductCode = nil
    }
}
struct AlbumQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [AlbumEntity] {
        var values: [AlbumEntity] = []
        for id in identifiers.prefix(50) {
            let r = try await Library().api("getAlbum", ["id": id])
            if let a = r["album"] as? [String: Any], let name = a["name"] as? String {
                values.append(AlbumEntity(id: id, title: name, artistName: a["artist"] as? String ?? "", songs: Library.objects(a["song"]).map { SongEntity(Track($0)) }))
            }
        }
        return values
    }
}

@AppEntity(schema: .audio.playlist)
struct PlaylistEntity {
    static let defaultQuery = PlaylistQuery()
    var id: String
    var title: String
    var owner: PlaylistOwnerUnion?
    var trackCount: Int
    var totalDuration: TimeInterval
    var createdByMe: Bool?
    var curatedForMe: Bool?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
    init(id: String, title: String) {
        self.id = id; self.title = title; owner = nil; trackCount = 0; totalDuration = 0; createdByMe = nil; curatedForMe = nil
    }
}
struct PlaylistQuery: EntityStringQuery {
    func suggestedEntities() async throws -> [PlaylistEntity] { try await Library().items("playlists").map { PlaylistEntity(id: $0.id, title: $0.title) } }
    func entities(for identifiers: [String]) async throws -> [PlaylistEntity] { try await suggestedEntities().filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [PlaylistEntity] {
        let q = MusicText.normal(string)
        guard !q.isEmpty else { return [] }
        return try await suggestedEntities().filter { MusicText.normal($0.title).contains(q) }
    }
}

@UnionValue
enum AudioEntity {
    case song(SongEntity)
    case playlist(PlaylistEntity)

    struct AudioIntentValueQuery: IntentValueQuery {
        func values(for input: AudioSearch) async throws -> [AudioEntity] {
            switch input.criteria {
            case .searchQuery(let query):
                let songs = try await SongQuery().entities(matching: query)
                let lists = try await PlaylistQuery().entities(matching: query)
                return songs.map(AudioEntity.song) + lists.map(AudioEntity.playlist)
            case .unspecified:
                let starred = try await Library().favorites()
                let tracks = starred.isEmpty ? try await Library().random() : starred
                return tracks.prefix(20).map { .song(SongEntity($0)) }
            case .url:
                // No public song URL scheme is registered. Never fetch arbitrary Siri URLs.
                return []
            default: return []
            }
        }
    }
}

@AppEnum(schema: .audio.playbackAttributes)
enum PlaybackAttributes: String {
    case shuffle
    case `repeat`
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.shuffle: "随机", .repeat: "循环"]
}
@AppEnum(schema: .audio.queueInsertionLocation)
enum QueueInsertionLocation: String {
    case next
    case tail
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.next: "下一首", .tail: "队列末尾"]
}
@AppEntity(schema: .audio.warmupAudioQueueResult)
struct WarmupAudioQueueResult: TransientAppEntity {
    var displayRepresentation: DisplayRepresentation { "播放队列" }
    init() {}
}

@AppIntent(schema: .audio.playAudio)
struct PlayAudioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放音乐"
    static let description = IntentDescription("从云音乐 AI 的音乐服务器播放歌曲或播放列表。")
    var audioEntity: AudioEntity
    @Parameter(default: []) var playbackAttributes: Set<PlaybackAttributes>
    var queueLocation: QueueInsertionLocation?
    var warmupAudioQueueResult: WarmupAudioQueueResult?

    @MainActor
    func perform() async throws -> some IntentResult {
        let tracks: [Track]
        switch audioEntity {
        case .song(let song): tracks = [try await Library().song(song.id)]
        case .playlist(let list): tracks = try await Library().playlist(list.id)
        }
        guard !tracks.isEmpty else { throw MusicError("没有找到可以播放的音频") }
        let player = MusicPlayer.shared
        player.shuffle = playbackAttributes.contains(.shuffle); player.repeatQueue = playbackAttributes.contains(.repeat)
        switch queueLocation {
        case .next: try await player.insert(tracks, next: true)
        case .tail: try await player.insert(tracks, next: false)
        case nil: try await player.play(player.shuffle ? tracks.shuffled() : tracks)
        }
        return .result()
    }
}

#if SIRI_AI_PREVIEW
@AppIntent(.tool)
#endif
struct SearchMusicIntent: AppIntent {
    static let title: LocalizedStringResource = "搜索音乐"
    static let description = IntentDescription("按歌名或歌手搜索云音乐 AI 连接的 Subsonic 曲库，返回可播放的歌曲供选择。")
    @Parameter(title: "歌名或歌手", description: "要查找的歌曲名称和歌手，支持简体和繁体中文") var query: String
    func perform() async throws -> some IntentResult & ReturnsValue<[SongEntity]> {
        .result(value: try await SongQuery().entities(matching: query))
    }
}

enum TransportAction: String, AppEnum {
    case play, pause, next, previous
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "播放操作"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.play: "继续播放", .pause: "暂停", .next: "下一首", .previous: "上一首"]
}
#if SIRI_AI_PREVIEW
@AppIntent(.tool)
#endif
struct ControlPlaybackIntent: AppIntent {
    static let title: LocalizedStringResource = "控制播放"
    static let description = IntentDescription("继续、暂停云音乐 AI，或切换到播放队列的上一首和下一首。")
    @Parameter(title: "操作", description: "继续播放、暂停、下一首或上一首") var action: TransportAction
    @MainActor func perform() async throws -> some IntentResult {
        let p = MusicPlayer.shared
        guard p.current != nil else { throw MusicError("请先选择歌曲播放") }
        switch action { case .play: p.resume(); case .pause: p.pause(); case .next: await p.next(); case .previous: await p.previous() }
        return .result()
    }
}

struct CloudMusicShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SearchMusicIntent(), phrases: ["在\(.applicationName)搜索音乐"], shortTitle: "搜索音乐", systemImageName: "magnifyingglass")
    }
}
