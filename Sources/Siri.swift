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
        id = track.id; duration = track.duration
        composerName = nil; internationalStandardRecordingCode = nil; album = nil
        artists = track.artistID.map { [ArtistEntity(id:$0,name:track.artist)] } ?? []; composers = []
        title = track.title; artistName = track.artist; albumTitle = track.album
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
    init(id: String, name: String) { self.id = id; albums = []; songs = []; self.name = name }
}
struct ArtistQuery: EntityStringQuery {
    func entities(matching string:String) async throws -> [ArtistEntity] {
        try await Library().artists(string).map { ArtistEntity(id:$0.id,name:$0.name) }
    }
    func suggestedEntities() async throws -> [ArtistEntity] {
        try await Library().items("artists").prefix(50).map { ArtistEntity(id:$0.id,name:$0.title) }
    }
    func entities(for identifiers: [String]) async throws -> [ArtistEntity] {
        var values: [ArtistEntity] = []
        for id in identifiers.prefix(50) {
            let artist=try await Library().artist(id)
            values.append(ArtistEntity(id:artist.id,name:artist.name))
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
        self.id = id; self.songs = songs
        artists = []; universalProductCode = nil
        self.title = title; self.artistName = artistName
    }
}
struct AlbumQuery: EntityStringQuery {
    func entities(matching string:String) async throws -> [AlbumEntity] {
        for query in Library().queryVariants(string) {
            let r=try await Library().api("search3",["query":query,"albumCount":"50","artistCount":"0","songCount":"0"])
            let values=Library.objects((r["searchResult3"] as? [String:Any])?["album"]).compactMap { value -> AlbumEntity? in
                guard let id=value["id"] as? String,let title=value["name"] as? String else { return nil }
                return AlbumEntity(id:id,title:title,artistName:value["artist"] as? String ?? "",songs:[])
            }
            if !values.isEmpty { return values }
        }
        return []
    }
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
        self.id = id; trackCount = 0; totalDuration = 0; createdByMe = nil; curatedForMe = nil; owner = nil; self.title = title
    }
}
struct PlaylistQuery: EntityStringQuery {
    func suggestedEntities() async throws -> [PlaylistEntity] { try await Library().items("playlists").map { PlaylistEntity(id: $0.id, title: $0.title) } }
    func entities(for identifiers: [String]) async throws -> [PlaylistEntity] {
        var values:[PlaylistEntity]=[]
        if identifiers.contains(where:{ArtistPlaylist.artistID($0)==nil}) { values=try await suggestedEntities().filter { identifiers.contains($0.id) } }
        for id in identifiers.prefix(100) {
            if let artistID=ArtistPlaylist.artistID(id) { values.append(ArtistPlaylist.entity(try await Library().artist(artistID))) }
        }
        return values
    }
    func entities(matching string: String) async throws -> [PlaylistEntity] {
        let q = MusicText.normal(string)
        guard !q.isEmpty else { return [] }
        let lists=((try? await suggestedEntities()) ?? []).filter { MusicText.normal($0.title).contains(q) }
        let exact=lists.filter { MusicText.normal($0.title)==q }
        if !exact.isEmpty { return exact }
        let name=AudioRequestText(string).artist
        let artists=try await Library().artists(name).filter { MusicText.normal($0.name)==MusicText.normal(name) }
        return artists.map(ArtistPlaylist.entity)+lists
    }
}

@UnionValue
enum AudioEntity {
    case song(SongEntity)
    case artist(ArtistEntity)
    case album(AlbumEntity)
    case playlist(PlaylistEntity)
    case liveRadioStation(RadioEntity)
    case podcastShow(PodcastShowEntity)
    case podcastEpisode(PodcastEpisodeEntity)

    struct AudioIntentValueQuery: IntentValueQuery {
        func values(for input: AudioSearch) async throws -> [AudioEntity] {
            switch input.criteria {
            case .searchQuery(let query):
                return try await AudioCatalog.resolve(query)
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
    static let description = IntentDescription("从云音乐 AI 的音乐服务器播放单曲、歌手的全部歌曲、专辑、播放列表或电台。歌手会创建多首歌曲队列并连续播放。")
    var audioEntity: AudioEntity
    @Parameter(default: []) var playbackAttributes: Set<PlaybackAttributes>
    var queueLocation: QueueInsertionLocation?
    var warmupAudioQueueResult: WarmupAudioQueueResult?

    @MainActor
    func perform() async throws -> some IntentResult {
        let tracks=try await AudioCatalog.tracks(for:audioEntity)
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
        AppShortcut(intent: ResumeMusicIntent(), phrases: ["用\(.applicationName)播放音乐", "继续播放\(.applicationName)"], shortTitle: "继续播放音乐", systemImageName: "play.circle")
        AppShortcut(intent: PlayRadioIntent(), phrases: ["用\(.applicationName)播放电台"], shortTitle: "播放电台", systemImageName: "radio")
        AppShortcut(intent: PlayPodcastIntent(), phrases: ["用\(.applicationName)播放\(\.$show)播客", "用\(.applicationName)收听\(\.$show)", "用\(.applicationName)播放播客"], shortTitle: "播放播客", systemImageName: "mic")
        AppShortcut(intent: PlayArtistIntent(), phrases: ["用\(.applicationName)播放\(\.$artist)的歌", "用\(.applicationName)播放\(\.$artist)的列表", "用\(.applicationName)播放歌手音乐"], shortTitle: "播放歌手音乐", systemImageName: "person.wave.2")
        AppShortcut(intent: PauseMusicIntent(), phrases: ["暂停\(.applicationName)"], shortTitle: "暂停播放", systemImageName: "pause.circle")
        AppShortcut(intent: NextMusicIntent(), phrases: ["\(.applicationName)下一首"], shortTitle: "下一首", systemImageName: "forward.end")
        AppShortcut(intent: PreviousMusicIntent(), phrases: ["\(.applicationName)上一首"], shortTitle: "上一首", systemImageName: "backward.end")
    }
}

@AppEntity(schema: .audio.liveRadioStation)
struct RadioEntity {
    static let defaultQuery = RadioQuery()
    let id: String
    var title: String
    var providerName: String?
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
    init(id: String, title: String) { self.id = id; providerName = "音乐服务器"; self.title = title }
}
struct RadioQuery: EntityStringQuery {
    func suggestedEntities() async throws -> [RadioEntity] { try await Library().items("radio").map { RadioEntity(id: $0.id, title: $0.title) } }
    func entities(for identifiers: [String]) async throws -> [RadioEntity] { try await suggestedEntities().filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [RadioEntity] {
        let q = MusicText.normal(string)
        guard !q.isEmpty else { return [] }
        return try await suggestedEntities().filter { MusicText.normal($0.title).contains(q) || q.contains(MusicText.normal($0.title)) }
    }
    func tracks(for id: String) async throws -> [Track] { try await Library().children(LibraryItem(id: id, title: "电台", kind: "radio")).1 }
}

#if SIRI_AI_PREVIEW
@AppIntent(.tool)
#endif
struct ResumeMusicIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "继续播放音乐"
    static let description = IntentDescription("无需参数即可恢复云音乐 AI 的上次播放队列；没有历史队列时播放收藏或随机歌曲，适合耳机连接自动化。")
    @MainActor func perform() async throws -> some IntentResult { try await MusicPlayer.shared.restoreOrPlay(); return .result() }
}

#if SIRI_AI_PREVIEW
@AppIntent(.tool)
#endif
struct PlayRadioIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "播放电台"
    static let description = IntentDescription("播放云音乐 AI 服务器上的指定网络电台。可在快捷指令中预先选好电台。")
    @Parameter(title: "电台", description: "在音乐服务器中配置的网络电台") var station: RadioEntity
    @MainActor func perform() async throws -> some IntentResult {
        try await MusicPlayer.shared.play(RadioQuery().tracks(for: station.id)); return .result()
    }
}
struct PlayArtistIntent: AudioPlaybackIntent {
    static let title:LocalizedStringResource="播放歌手音乐"
    static let description=IntentDescription("播放服务器中指定歌手的歌曲列表，依次连续播放多首歌曲。可在快捷指令里预选歌手。")
    @Parameter(title:"歌手",description:"要播放歌曲列表的歌手，支持简体与繁体中文") var artist:ArtistEntity
    static var parameterSummary:some ParameterSummary { Summary("播放\(\.$artist)的歌曲列表") }
    @MainActor func perform() async throws -> some IntentResult {
        let tracks=try await Library().artistSongs(artist.id)
        guard !tracks.isEmpty else { throw MusicError("服务器中没有找到这位歌手的歌曲") }
        try await MusicPlayer.shared.play(tracks)
        return .result()
    }
}
struct PauseMusicIntent: AppIntent {
    static let title: LocalizedStringResource = "暂停播放"
    @MainActor func perform() async throws -> some IntentResult { MusicPlayer.shared.pause(); return .result() }
}
struct NextMusicIntent: AppIntent {
    static let title: LocalizedStringResource = "下一首"
    @MainActor func perform() async throws -> some IntentResult { await MusicPlayer.shared.next(); return .result() }
}
struct PreviousMusicIntent: AppIntent {
    static let title: LocalizedStringResource = "上一首"
    @MainActor func perform() async throws -> some IntentResult { await MusicPlayer.shared.previous(); return .result() }
}
