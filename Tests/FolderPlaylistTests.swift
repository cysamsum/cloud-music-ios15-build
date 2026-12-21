import XCTest
@testable import CloudMusicAI

final class FolderPlaylistTests:XCTestCase {
    let server = Server(address:"https://folders.example.org",username:"test")
    func testPlaylistNamesAndSongsUseSimplifiedPinyinAndKeepIdentity() async throws {
        let names = ["周杰倫收藏", "張學友現場", "陳奕迅精選", "Beyond", "郭富城", "李宗盛"]
        let folder = FolderPlaylist(id:"2",name:names[2],folder:LibraryItem(id:"dir",title:"目录",kind:"directory"),recursive:true,tracks:[])
        let library = Library(server:server) { method,params in
            if method == "getPlaylists" {
                return ["playlists":["playlist":names.enumerated().map { index,name in
                    ["id":String(index),"name":name,"comment":index == 2 ? folder.comment : ""]
                }]]
            }
            XCTAssertEqual(method,"getPlaylist")
            return ["playlist":["id":params["id"] ?? "","name":names[Int(params["id"] ?? "0") ?? 0],"comment":params["id"] == "2" ? folder.comment : "","entry":[["id":"zhou","title":"周杰倫"],["id":"chen","title":"陳奕迅"],["id":"li","title":"李宗盛"],["id":"chen2","title":"陈奕迅"]]]]
        }
        let items = try await library.items("playlists")
        XCTAssertEqual(items.map(\.title),["Beyond","陳奕迅精選","郭富城","李宗盛","張學友現場","周杰倫收藏"])
        XCTAssertEqual(items.map(\.id),["3","2","4","5","1","0"])
        XCTAssertEqual(items[1].kind,"folderPlaylist")
        let folders = try await library.folderPlaylists()
        XCTAssertEqual(folders.map(\.id),["2"])
        for item in [items[0],items[1]] {
            let (_,tracks) = try await library.children(item)
            XCTAssertEqual(tracks.map(\.id),["chen","chen2","li","zhou"])
            XCTAssertEqual(tracks.map(\.title),["陳奕迅","陈奕迅","李宗盛","周杰倫"])
        }
    }
    func testRootIncludesLooseTracksShortcutsAndDeduplicatesFolders() async throws {
        let library = Library(server:server) { method,_ in
            XCTAssertEqual(method,"getIndexes")
            return ["indexes":["index":[["artist":[["id":"a","name":"歌手"]]]],"shortcut":[["id":"a","name":"重复"],["id":"b","name":"快捷目录"]],"child":[["id":"song","title":"根目录.mp3"],["id":"video","isVideo":true]]]]
        }
        let (folders,songs) = try await library.children(LibraryItem(id:"1",title:"根",kind:"folderRoot"))
        XCTAssertEqual(folders.map(\.id),["a","b"]); XCTAssertEqual(songs.map(\.id),["song"])
    }
    func testRecursiveScanRetainsOrderHandlesCyclesAndDuplicatesWithoutVideo() async throws {
        let library = Library(server:server) { _,params in
            if params["id"] == "root" { return ["directory":["child":[["id":"s1","title":"1.mp3"],["id":"sub","title":"子目录","isDir":true],["id":"video","isVideo":true]]]] }
            return ["directory":["child":[["id":"root","isDir":true],["id":"s1"],["id":"s2","title":"2.mp3"]]]]
        }
        let folder = LibraryItem(id:"root",title:"根",kind:"directory")
        let direct = try await library.folderSongs(folder,recursive:false)
        let recursive = try await library.folderSongs(folder,recursive:true)
        XCTAssertEqual(direct.map(\.id),["s1"]); XCTAssertEqual(recursive.map(\.id),["s1","s2"])
    }
    func testServerPlaylistCreationAndReplacementAreVisibleToAnotherClient() async throws {
        let backend = FolderPlaylistBackend()
        var library = Library(server:server,request:backend.read)
        library.mutationOverride = backend.write
        let a = Track(["id":"a"]), b = Track(["id":"b"]), c = Track(["id":"c"])
        let list = try await library.createFolderPlaylist(name:"目录歌单",folder:LibraryItem(id:"dir",title:"目录",kind:"directory"),recursive:true,tracks:[a,b])
        XCTAssertEqual(list.tracks.map(\.id),["a","b"])
        let diff = FolderPlaylistUpdate(before:list,tracks:[b,c])
        XCTAssertEqual(diff.added.map(\.id),["c"]); XCTAssertEqual(diff.removed.map(\.id),["a"])
        XCTAssertEqual(backend.ids,["a","b"],"Preview must not write the server")
        _ = try await library.replaceFolderPlaylist(list,tracks:diff.tracks)
        let otherClient = Library(server:server,request:backend.read)
        let remote = try await otherClient.folderPlaylist(list.id)
        XCTAssertEqual(remote?.tracks.map(\.id),["b","c"])
        XCTAssertEqual(remote?.folder.id,"dir"); XCTAssertEqual(remote?.recursive,true)
        let empty = try await library.replaceFolderPlaylist(try XCTUnwrap(remote),tracks:[])
        XCTAssertTrue(empty.tracks.isEmpty)
    }
    func testConcurrentServerEditIsDetectedBeforeOverwrite() async throws {
        let backend = FolderPlaylistBackend()
        var library = Library(server:server,request:backend.read); library.mutationOverride = backend.write
        let saved = try await library.createFolderPlaylist(name:"歌单",folder:LibraryItem(id:"dir",title:"目录",kind:"directory"),recursive:false,tracks:[Track(["id":"a"])])
        backend.ids.append("edited-on-other-device")
        let writes = backend.writes
        do { _ = try await library.replaceFolderPlaylist(saved,tracks:[]); XCTFail("Must reject stale preview") } catch {}
        XCTAssertEqual(backend.writes,writes); XCTAssertEqual(backend.ids,["a","edited-on-other-device"])
    }
    func testRepeatedSongIDsAndFormEncodingRetainOrderAndDoNotLeakToURLBodyMode() throws {
        let items = ["a+b","two & three"].map { URLQueryItem(name:"songId",value:$0) }
        let request = try Library.playlistRequest(server:server,method:"createPlaylist",params:["playlistId":"list"],repeated:items,formPost:true)
        XCTAssertNil(request.url?.query); XCTAssertEqual(request.httpMethod,"POST")
        let body = try XCTUnwrap(String(data:try XCTUnwrap(request.httpBody),encoding:.utf8))
        let values = try XCTUnwrap(URLComponents(string:"https://example.org/?" + body)?.queryItems)
        XCTAssertEqual(values.filter { $0.name == "songId" }.compactMap(\.value),["a+b","two & three"])
        XCTAssertEqual(FolderPlaylist.source("unrelated playlist comment"),nil)
    }
    func testFailedSubfolderScanCannotProducePartialReplacement() async throws {
        let library = Library(server:server) { _,params in
            if params["id"] == "root" { return ["directory":["child":[["id":"a"],["id":"broken","isDir":true]]]] }
            throw URLError(.timedOut)
        }
        do { _ = try await library.folderSongs(LibraryItem(id:"root",title:"目录",kind:"directory"),recursive:true); XCTFail("Incomplete scan must fail") }
        catch { XCTAssertEqual((error as? URLError)?.code,.timedOut) }
    }
}

private final class FolderPlaylistBackend {
    var ids:[String] = [], comment = "", name = ""
    var writes = 0
    func read(_ method:String,_ params:[String:String]) async throws -> [String:Any] {
        if method == "getPlaylist" { return ["playlist":["id":"remote-list","name":name,"comment":comment,"entry":ids.map { ["id":$0] }]] }
        if method == "getPlaylists" { return ["playlists":["playlist":[["id":"remote-list","name":name,"comment":comment]]]] }
        throw MusicError("Unexpected read")
    }
    func write(_ method:String,_ params:[String:String],_ repeated:[URLQueryItem]) async throws -> [String:Any] {
        writes += 1
        if method == "createPlaylist" {
            if let name = params["name"] { self.name = name }
            ids = repeated.filter { $0.name == "songId" }.compactMap(\.value)
            return ["playlist":["id":"remote-list"]]
        }
        if method == "updatePlaylist" { comment = params["comment"] ?? comment; return [:] }
        throw MusicError("Unexpected write")
    }
}
