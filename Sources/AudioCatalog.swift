import Foundation

struct CatalogArtist: Hashable {
    var id:String
    var name:String
    static let namePrefix="cloudmusic:artist-name:"
    static func named(_ name:String) -> Self { Self(id:namePrefix+Data(name.utf8).base64EncodedString(),name:name) }
    static func decodeName(_ id:String) -> String? {
        guard id.hasPrefix(namePrefix),let data=Data(base64Encoded:String(id.dropFirst(namePrefix.count))),
              let name=String(data:data,encoding:.utf8),!name.isEmpty,name.count<=300 else { return nil }
        return name
    }
    static func matches(_ track:Track,_ name:String) -> Bool {
        let artist=MusicQuery(track).artist, target=MusicText.normal(name)
        guard !target.isEmpty else { return false }
        return MusicText.normal(artist)==target || artist.components(separatedBy:CharacterSet(charactersIn:"、/&,;；，")).contains { MusicText.normal($0)==target }
    }
}

struct AudioRequestText {
    let query:String
    let artist:String
    let collection:Bool
    var prefersPlaylist:Bool { query.range(of:#"(?:列表|歌单|歌單)$"#,options:.regularExpression) != nil }
    init(_ value:String) {
        var q=value.trimmingCharacters(in:.whitespacesAndNewlines)
        q=q.replacingOccurrences(of:#"^(?:请|請|帮我|幫我)?\s*(?:(?:用|在)(?:云音乐|雲音樂)\s*(?:AI)?\s*)?(?:播放|听|聽)\s*"#,with:"",options:[.regularExpression,.caseInsensitive])
        query=q
        let pattern=#"(?:的)?(?:所有歌曲|全部歌曲|歌曲列表|播放列表|歌曲|音乐|音樂|列表|歌单|歌單|歌)$"#
        let stripped=q.replacingOccurrences(of:pattern,with:"",options:.regularExpression).trimmingCharacters(in:.whitespacesAndNewlines)
        collection=stripped != q && !stripped.isEmpty
        artist=(collection ? stripped:q).replacingOccurrences(of:#"^歌手\s*"#,with:"",options:.regularExpression)
    }
}

enum ArtistPlaylist {
    static let prefix="cloudmusic:artist-list:"
    static func entity(_ artist:CatalogArtist) -> PlaylistEntity {
        PlaylistEntity(id:prefix+Data(artist.id.utf8).base64EncodedString(),title:artist.name+"的歌曲列表")
    }
    static func artistID(_ id:String) -> String? {
        guard id.hasPrefix(prefix),let data=Data(base64Encoded:String(id.dropFirst(prefix.count))),
              let value=String(data:data,encoding:.utf8),!value.isEmpty,value.count<=1000 else { return nil }
        return value
    }
}

extension Library {
    func artists(_ query:String) async throws -> [CatalogArtist] {
        let q=MusicText.normal(query)
        guard !q.isEmpty else { return [] }
        var results:[CatalogArtist]=[]
        for text in queryVariants(query) {
            let r=try await api("search3",["query":text,"artistCount":"50","albumCount":"0","songCount":"0"])
            results=Self.objects((r["searchResult3"] as? [String:Any])?["artist"]).compactMap {
                guard let id=$0["id"] as? String,let name=$0["name"] as? String else { return nil }
                return CatalogArtist(id:id,name:name)
            }
            if !results.isEmpty { break }
        }
        // File-oriented libraries can have artist-prefixed filenames and no ID3
        // artist index. Discover a named collection without treating a song title
        // that merely mentions the singer as an artist match.
        if !results.contains(where:{MusicText.normal($0.name)==q}) {
            let songs=try await search(query)
            if let track=songs.first(where:{CatalogArtist.matches($0,query)}) {
                let name=MusicText.normal(MusicQuery(track).artist)==q ? MusicQuery(track).artist:query
                results.insert(.named(name),at:0)
            }
        }
        return MusicText.sortArtists(results, name: \.name)
    }
    func artist(_ id:String) async throws -> CatalogArtist {
        if let name=CatalogArtist.decodeName(id) { return .named(name) }
        let r=try await api("getArtist",["id":id])
        guard let a=r["artist"] as? [String:Any],let name=a["name"] as? String else { throw MusicError("歌手不存在") }
        return CatalogArtist(id:id,name:name)
    }
    func artistSongs(_ id:String) async throws -> [Track] {
        if let name=CatalogArtist.decodeName(id) { return try await artistSongs(named:name) }
        let r=try await api("getArtist",["id":id])
        guard let artist=r["artist"] as? [String:Any],let name=artist["name"] as? String else { throw MusicError("歌手不存在") }
        let albums=Self.objects(artist["album"]).compactMap { $0["id"] as? String }
        var tracks:[Track]=[], seen=Set<String>()
        // Bounded parallel requests retain server album/track order. A singer's
        // entity expands to its songs, rather than one arbitrary search result.
        for start in stride(from:0,to:albums.count,by:4) {
            let batch=Array(albums[start..<min(start+4,albums.count)])
            let fetched=try await withThrowingTaskGroup(of:(Int,[Track]).self) { group in
                for (index,id) in batch.enumerated() {
                    group.addTask { (index,try await tracksForAlbum(id)) }
                }
                var values:[Int:[Track]]=[:]
                for try await (index,songs) in group { values[index]=songs }
                return batch.indices.flatMap { values[$0] ?? [] }
            }
            for track in fetched where (track.artistID==id || CatalogArtist.matches(track,name)) && seen.insert(track.key).inserted { tracks.append(track) }
        }
        if tracks.isEmpty { return try await artistSongs(named:name) }
        return tracks
    }
    func tracksForAlbum(_ id:String) async throws -> [Track] { try await tracks("getAlbum","album","song",["id":id]) }
    func artistSongs(named name:String) async throws -> [Track] {
        for text in queryVariants(name) {
            var result:[Track]=[], seen=Set<String>(), previousPage:[String]=[]
            var offset=0
            while true {
                try Task.checkCancellation()
                let songs=try await tracks("search3","searchResult3","song",["query":text,"songCount":"100","songOffset":String(offset),"albumCount":"0","artistCount":"0"])
                let page=songs.map(\.key)
                // Some older servers ignore songOffset. Do not spin forever or
                // append duplicate pages on those servers.
                if !page.isEmpty && page==previousPage { throw MusicError("服务器没有正确返回歌曲分页，请选择服务器上已保存的播放列表") }
                previousPage=page
                for song in songs where CatalogArtist.matches(song,name) && seen.insert(song.key).inserted { result.append(song) }
                if songs.count<100 { break }
                offset += songs.count
                guard offset<=50_000 else { throw MusicError("歌手曲库过大，请改为播放专辑或已保存的播放列表") }
            }
            if !result.isEmpty { return result }
        }
        return []
    }
    func queryVariants(_ query:String) -> [String] {
        var values:[String]=[]
        for value in [query,MusicText.simplify(query),query.applyingTransform(StringTransform("Simplified-Traditional"),reverse:false) ?? query] where !values.contains(value) { values.append(value) }
        return values
    }
}

enum AudioCatalog {
    static func resolve(_ query:String,library:Library=Library()) async throws -> [AudioEntity] {
        let request=AudioRequestText(query), q=MusicText.normal(request.query)
        guard !q.isEmpty else { return [] }
        let lists=(try? await library.items("playlists")) ?? []
        let exactLists=lists.filter { MusicText.normal($0.title)==q }
        if !exactLists.isEmpty { return exactLists.map { .playlist(PlaylistEntity(id:$0.id,title:$0.title)) } }
        let podcast = PodcastRequestText(query), pq = MusicText.normal(podcast.query)
        let shows = (try? await library.podcastShows()) ?? []
        let matchingShows = shows.filter { !pq.isEmpty && (MusicText.normal($0.title) == pq || podcast.explicit && MusicText.normal($0.title).contains(pq)) }
        if !matchingShows.isEmpty {
            if podcast.latest {
                var values: [AudioEntity] = []
                for show in matchingShows.prefix(5) {
                    let episodes = try await library.podcastEpisodes(showID: show.id)
                    if let latest = episodes.enumerated().sorted(by: {
                        let a = $0.element.date ?? .distantPast, b = $1.element.date ?? .distantPast
                        return a == b ? $0.offset < $1.offset : a > b
                    }).first?.element { values.append(.podcastEpisode(PodcastEpisodeEntity(latest))) }
                }
                return values
            }
            return matchingShows.map { .podcastShow(PodcastShowEntity($0)) }
        }
        if podcast.explicit {
            return try await library.podcastEpisodes().filter {
                let title = MusicText.normal($0.track.title)
                return !pq.isEmpty && (title.contains(pq) || MusicText.normal($0.show.title + $0.track.title) == pq)
            }.prefix(50).map { .podcastEpisode(PodcastEpisodeEntity($0)) }
        }
        let artists=try await library.artists(request.artist).filter { MusicText.normal($0.name)==MusicText.normal(request.artist) }
        if !artists.isEmpty {
            return request.prefersPlaylist ? artists.map { .playlist(ArtistPlaylist.entity($0)) } : artists.map { .artist(ArtistEntity(id:$0.id,name:$0.name)) }
        }
        let songs=try await library.search(request.query)
        let stations=((try? await library.items("radio")) ?? []).filter { MusicText.normal($0.title).contains(q) || q.contains(MusicText.normal($0.title)) }
        let matchingLists=lists.filter { MusicText.normal($0.title).contains(q) }
        return songs.map { .song(SongEntity($0)) } + matchingLists.map { .playlist(PlaylistEntity(id:$0.id,title:$0.title)) } + stations.map { .liveRadioStation(RadioEntity(id:$0.id,title:$0.title)) }
    }
    static func tracks(for value:AudioEntity,library:Library=Library()) async throws -> [Track] {
        switch value {
        case .song(let song): return [try await library.song(song.id)]
        case .artist(let artist): return try await library.artistSongs(artist.id)
        case .album(let album): return try await library.tracksForAlbum(album.id)
        case .playlist(let list):
            if let id=ArtistPlaylist.artistID(list.id) { return try await library.artistSongs(id) }
            return try await library.playlist(list.id)
        case .liveRadioStation(let station): return try await library.children(LibraryItem(id:station.id,title:station.title,kind:"radio")).1
        case .podcastShow(let show): return try await library.podcastQueue(show.id)
        case .podcastEpisode(let episode):
            guard let ids = CatalogPodcastEpisode.identifiers(episode.id),
                  let value = try await library.podcastEpisodes(showID: ids.show).first(where: { $0.track.id == ids.episode }) else { throw MusicError("播客单集不存在或尚未准备完成") }
            return [value.track]
        }
    }
}
