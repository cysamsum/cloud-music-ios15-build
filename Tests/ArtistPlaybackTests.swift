import XCTest
@testable import CloudMusicAI

final class ArtistPlaybackTests:XCTestCase {
    func testPinyinOrderingNormalizesTraditionalNamesAndKeepsDisplayNamesAndDistinctIDs() {
        let names=["張學友","陳奕迅","Adele","周杰倫","郭富城","李宗盛","Beyond"]
        XCTAssertEqual(MusicText.sortArtists(names,name:{$0}),["Adele","Beyond","陳奕迅","郭富城","李宗盛","張學友","周杰倫"])
        XCTAssertEqual(MusicText.pinyinSortKey("張學友"),MusicText.pinyinSortKey("张学友"))
        XCTAssertEqual(MusicText.pinyinSortKey("周杰倫"),MusicText.pinyinSortKey("周杰伦"))
        let values=[LibraryItem(id:"traditional",title:"張學友",kind:"artist"),LibraryItem(id:"simplified",title:"张学友",kind:"artist")]
        XCTAssertEqual(MusicText.sortArtists(values,name:\.title).map(\.id),["traditional","simplified"])
    }
    func testArtistBrowserSortsAcrossServerIndexGroupsAndPreservesOriginalNames() async throws {
        let lib=Library(server:Server()) { method,_ in
            XCTAssertEqual(method,"getArtists")
            return ["artists":["index":[["artist":[["id":"z","name":"張學友"],["id":"l","name":"李宗盛"]]],["artist":[["id":"c","name":"陳奕迅"]]]]]]
        }
        let artists=try await lib.items("artists")
        XCTAssertEqual(artists.map(\.id),["c","l","z"])
        XCTAssertEqual(artists.map(\.title),["陳奕迅","李宗盛","張學友"])
        XCTAssertTrue(artists.allSatisfy { $0.kind=="artist" })
    }
    func testFileOrientedArtistFoldersAlsoUsePinyinAndArtistRowsRemainPlayable() async throws {
        let lib=Library(server:Server()) { method,_ in
            XCTAssertEqual(method,"getIndexes")
            return ["indexes":["index":[["artist":[["id":"z","name":"張學友"],["id":"c","name":"陳奕迅"]]]]]]
        }
        let (folders,tracks)=try await lib.children(LibraryItem(id:"root",title:"音乐",kind:"folderRoot"))
        XCTAssertEqual(folders.map(\.id),["c","z"]); XCTAssertTrue(tracks.isEmpty)
        let (_,songs)=try await library().children(LibraryItem(id:"artist1",title:"張學友",kind:"artist"))
        XCTAssertEqual(songs.map(\.id),["s1","s2"])
    }
    private func library(index:Bool=true,ignoreOffset:Bool=false,savedList:Bool=false) -> Library {
        Library(server:Server()) { method,p in
            let song:[String:Any]=["id":"s1","title":"吻別","artist":"張學友","duration":240]
            let second:[String:Any]=["id":"s2","title":"祝福","artist":"張學友","duration":250]
            let other:[String:Any]=["id":"other","title":"張學友的故事","artist":"其他歌手"]
            switch method {
            case "getPlaylists": return ["playlists":["playlist":savedList ? [["id":"saved","name":"張學友的列表"]]:[]]]
            case "getPlaylist": return ["playlist":["entry":[second,song]]]
            case "getInternetRadioStations": return ["internetRadioStations":["internetRadioStation":[]]]
            case "getSong": return ["song":song]
            case "getArtist": return ["artist":["name":"張學友","album":[["id":"album1"],["id":"album2"]]]]
            case "getAlbum": return ["album":["song":p["id"]=="album1" ? [song,other]:[song,second]]]
            case "search3":
                let q=MusicText.normal(p["query"] ?? "")
                if p["artistCount"]=="50" {
                    return ["searchResult3":["artist":index && q=="张学友" ? [["id":"artist1","name":"張學友"]]:[]]]
                }
                if ["吻别","张学友吻别"].contains(q) { return ["searchResult3":["song":[song]]] }
                guard q=="张学友" else { return ["searchResult3":["song":[]]] }
                let offset=ignoreOffset ? 0:Int(p["songOffset"] ?? "0") ?? 0
                let all=(0..<105).map { n in ["id":"file-\(n)","title":"張學友-第\(n)首歌"] as [String:Any] }+[other]
                return ["searchResult3":["song":Array(all.dropFirst(offset).prefix(100))]]
            default: throw MusicError("Unexpected test request: \(method)")
            }
        }
    }
    func testArtistPhrasesAndBareNamesCreateArtistEntities() async throws {
        for q in ["张学友","播放張學友","播放张学友的歌","张学友的全部歌曲"] {
            let values=try await AudioCatalog.resolve(q,library:library())
            XCTAssertEqual(values.count,1,q)
            guard case .artist(let artist)=try XCTUnwrap(values.first) else { return XCTFail("Expected artist for \(q)") }
            XCTAssertEqual(artist.id,"artist1")
        }
    }
    func testArtistListRequestCreatesPlayableVirtualPlaylist() async throws {
        let lib=library()
        for q in ["張學友的列表","张学友的歌曲列表","用雲音樂 AI 播放歌手張學友的列表"] {
            let values=try await AudioCatalog.resolve(q,library:lib)
            guard case .playlist(let list)=try XCTUnwrap(values.first) else { return XCTFail("Expected artist playlist for \(q)") }
            XCTAssertEqual(ArtistPlaylist.artistID(list.id),"artist1")
            let tracks=try await AudioCatalog.tracks(for:values[0],library:lib)
            XCTAssertEqual(tracks.map(\.id),["s1","s2"])
        }
    }
    func testArtistExpandsAlbumsInOrderDeduplicatesAndExcludesOtherSingers() async throws {
        let tracks=try await AudioCatalog.tracks(for:.artist(ArtistEntity(id:"artist1",name:"張學友")),library:library())
        XCTAssertEqual(tracks.map(\.id),["s1","s2"])
    }
    func testFileBasedArtistCollectionLoadsBeyondFirstHundredSongs() async throws {
        let lib=library(index:false)
        let values=try await AudioCatalog.resolve("张学友的歌",library:lib)
        guard case .artist(let artist)=try XCTUnwrap(values.first) else { return XCTFail("Expected inferred file-based artist") }
        XCTAssertEqual(MusicText.normal(CatalogArtist.decodeName(artist.id) ?? ""),"张学友")
        let tracks=try await AudioCatalog.tracks(for:.artist(artist),library:lib)
        XCTAssertEqual(tracks.count,105)
        XCTAssertEqual(tracks.last?.id,"file-104")
    }
    func testServerIgnoringPaginationDoesNotLoopOrDuplicateSongs() async throws {
        do {
            _=try await library(index:false,ignoreOffset:true).artistSongs(named:"张学友")
            XCTFail("Do not silently truncate a singer's songs on a broken pagination endpoint")
        } catch { XCTAssertTrue(error.localizedDescription.contains("分页")) }
    }
    func testSpecificSongRequestDoesNotExpandIntoSingerCatalog() async throws {
        let lib=library(),values=try await AudioCatalog.resolve("张学友的吻别",library:lib)
        guard case .song=try XCTUnwrap(values.first) else { return XCTFail("A named song must remain a song") }
        let tracks=try await AudioCatalog.tracks(for:values[0],library:lib)
        XCTAssertEqual(tracks.map(\.id),["s1"])
    }
    func testExactSavedPlaylistTakesPrecedenceOverInferredArtistList() async throws {
        let lib=library(savedList:true),values=try await AudioCatalog.resolve("張學友的列表",library:lib)
        guard case .playlist=try XCTUnwrap(values.first) else { return XCTFail("Expected existing playlist") }
        let tracks=try await AudioCatalog.tracks(for:values[0],library:lib)
        XCTAssertEqual(tracks.map(\.id),["s1","s2"],"The selected saved playlist retains precedence and its songs use title pinyin order")
    }
    func testArtistMatchingDoesNotUseSongTitleAndAcceptsDuets() {
        XCTAssertFalse(CatalogArtist.matches(Track(["title":"張學友的故事","artist":"其他歌手"]),"张学友"))
        XCTAssertTrue(CatalogArtist.matches(Track(["title":"合唱","artist":"張學友 / 陳慧嫻"]),"张学友"))
        XCTAssertEqual(AudioRequestText("Mariah Carey").artist,"Mariah Carey")
    }
    func testExistingSavedQueueWithoutArtistIDStillDecodes() throws {
        let legacy=#"{"id":"s1","title":"吻別","artist":"張學友","album":"吻別","duration":240,"cover":"","streamID":"s1","kind":"song"}"#
        let track=try JSONDecoder().decode(Track.self,from:Data(legacy.utf8))
        XCTAssertEqual(track.id,"s1"); XCTAssertNil(track.artistID)
    }
}
